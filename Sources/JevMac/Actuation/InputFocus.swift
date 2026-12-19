import AppKit
import JevCore

/// A snapshot's window and keyboard target, retained only on the Mac. AX handles are immutable.
struct InputFocus: @unchecked Sendable {
    let window: AXUIElement
    let keyboard: AXUIElement?

    /// A key window can differ from the main window (a dialog, for example). Never use
    /// AX.focusedWindow's main/first-window fallback as evidence that activation finished.
    static func isKey(_ window: AXUIElement, pid: pid_t) -> Bool {
        NSWorkspace.shared.frontmostApplication?.processIdentifier == pid &&
        Apps.hasKeyboard(pid) &&
        AX.element(AX.app(pid), kAXFocusedWindowAttribute) == window &&
        (AX.string(window, kAXSubroleAttribute) != kAXStandardWindowSubrole || AX.bool(window, kAXMainAttribute) != false)
    }

    /// A page AXPress goes to a specific element. It does not need a text
    /// insertion point or keyboard focus inside the web area.
    static func canPressPage(_ window: AXUIElement, app: AppIdentity) -> Bool {
        guard isKey(window, pid: app.pid), !modal(window),
              let frame = AX.frame(window),
              ScreenCapture.windowsOnScreen().contains(where: { $0.pid == app.pid && frame.matches($0.frame) }),
              !AX.children(window).contains(where: { AX.string($0, kAXRoleAttribute) == kAXSheetRole }) else { return false }
        if let field = AX.focusedElement(pid: app.pid) {
            guard ancestor(field, roles: overlays) == nil,
                  AX.string(field, kAXSubroleAttribute) != kAXSecureTextFieldSubrole else { return false }
        }
        return true
    }

    // An app-local hit test cannot see another app covering the control.
    static func exposed(_ target: AXUIElement, frame: Frame) -> Bool {
        let (x, y) = frame.center
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(x), Float(y), &hit) == .success else { return false }
        for _ in 0..<32 {
            guard let node = hit else { return false }
            if CFEqual(node, target) { return true }
            hit = AXHitTester.parent(node)
        }
        return false
    }

    private static func owner(_ item: AXUIElement) -> AXUIElement? {
        AX.element(item, kAXWindowAttribute) ?? AX.element(item, kAXTopLevelUIElementAttribute)
    }

    private static func ancestor(_ item: AXUIElement, roles: Set<String>) -> AXUIElement? {
        var node = item
        for _ in 0..<40 {
            let role = AX.string(node, kAXRoleAttribute) ?? ""
            if roles.contains(role) { return node }
            guard role != kAXWindowRole, let parent = AX.element(node, kAXParentAttribute) else { break }
            node = parent
        }
        return nil
    }

    /// In a sheet, menu or popover itself, so one that is open does not cover it.
    static func inOverlay(_ item: AXUIElement?) -> Bool { item.flatMap { ancestor($0, roles: overlays) } != nil }

    private static let overlays: Set<String> = [kAXSheetRole, kAXMenuRole, "AXPopover"]
    private static func modal(_ window: AXUIElement) -> Bool {
        AX.bool(window, kAXModalAttribute) == true ||
        [kAXDialogSubrole, kAXSystemDialogSubrole, kAXFloatingWindowSubrole].contains(AX.string(window, kAXSubroleAttribute) ?? "")
    }

    /// Probe immediately. Spend only the remaining budget on each subsequent poll.
    static func poll(isolation: isolated (any Actor)? = #isolation, _ probe: (_ deadline: Double) -> Bool) async -> Bool {
        let deadline = Mono.now() + 0.300
        while !Task.isCancelled, Mono.now() < deadline {
            if probe(deadline) { return !Task.isCancelled }
            let remaining = deadline - Mono.now()
            guard remaining > 0 else { break }
            try? await Task.sleep(for: .seconds(min(remaining, 0.015)))
        }
        return false
    }

    /// A named element owns its window. With no prior look (open/new tab), follow the
    /// newly focused window instead, including a dialog that arrives during activation.
    static func acquire(_ app: AppIdentity, prior: InputFocus? = nil, target: ElementRef? = nil,
                        page: Bool = true, settling: Bool = false, enabled: @Sendable () -> Bool) async -> InputFocus? {
        guard enabled(), !Task.isCancelled, app.pid > 0, app.pid != getpid(),
              let running = NSRunningApplication(processIdentifier: app.pid),
              (running.bundleIdentifier ?? "") == app.bundleId, target == nil || (target?.pid == app.pid && target?.element.secure == false) else { return nil }
        let root = AX.app(app.pid)
        let requested = target.flatMap { owner($0.ref) } ?? prior?.window
        let browser = page && Browser.isBrowser(app.bundleId)
        var raised: AXUIElement?, previous: InputFocus?, ready: InputFocus?
        let ok = await poll { deadline in
            guard enabled(), !running.isTerminated else { return false }
            let key = AX.element(root, kAXFocusedWindowAttribute)
            let keyboard = AX.element(root, kAXFocusedUIElementAttribute)
            let overlay = keyboard.flatMap { ancestor($0, roles: overlays) }
            // A sheet can be the top-level owner of its controls while its parent stays key.
            let sameOverlay = overlay != nil && target.flatMap { ancestor($0.ref, roles: overlays) } == overlay
            if let key, let requested, key != requested, !sameOverlay, overlay != nil || modal(key) { return false }
            guard let window = (sameOverlay ? key : requested) ?? key ?? AX.element(root, kAXMainWindowAttribute)
                    ?? (AX.attr(root, kAXWindowsAttribute) as? [AXUIElement])?.first else { return false }
            let front = NSWorkspace.shared.frontmostApplication?.processIdentifier == app.pid
            // A Space transition can report the destination as key before it is on screen.
            let visible = front && key == window && AX.frame(window).map { frame in
                ScreenCapture.windowsOnScreen().contains { $0.pid == app.pid && frame.matches($0.frame) }
            } == true
            guard visible, isKey(window, pid: app.pid) else {
                previous = nil
                if raised != window, enabled(), Mono.now() < deadline {
                    raised = window
                    if AX.bool(window, kAXMinimizedAttribute) == true {
                        AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                    }
                    _ = running.activate(options: [])
                    guard overlay == nil else { return false }
                    AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                    AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
                }
                return false
            }
            if overlay != nil, target != nil, !sameOverlay { return false }
            if Blackout().covers(bundleId: app.bundleId, title: AX.string(window, kAXTitleAttribute)) { return false }
            if let keyboard, AX.string(keyboard, kAXSubroleAttribute) == kAXSecureTextFieldSubrole { return false }
            // Both the panel and direct executor resolve the target before acquisition.
            // A targeted press (including placing the caret) needs the window, not
            // keyboard focus in the web area. Untargeted keystrokes still need it.
            if let target {
                guard AX.string(target.ref, kAXSubroleAttribute) != kAXSecureTextFieldSubrole else { return false }
                guard AX.bool(target.ref, kAXEnabledAttribute) != false else { return false }
            }
            if target != nil, overlay == nil, !modal(window) {
                guard inOverlay(target?.ref) || !AX.children(window).contains(where: { AX.string($0, kAXRoleAttribute) == kAXSheetRole })
                else { return false }
                ready = InputFocus(window: window, keyboard: keyboard)
                return true
            }
            if browser, overlay == nil, !modal(window),
               keyboard.flatMap({ ancestor($0, roles: ["AXWebArea"]) }) == nil {
                // Never click a guessed point or send a key to leave the address bar.
                if let web = AX.find(in: window, maxNodes: 2000, maxDepth: 12, deadline: deadline,
                                     where: { _, role in role == "AXWebArea" }), enabled(), Mono.now() < deadline {
                    AXUIElementSetAttributeValue(web, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                }
                previous = nil
                return false
            }
            guard let keyboard, keyboard == window || owner(keyboard) == window ||
                    ancestor(keyboard, roles: [kAXWindowRole]) == window else {
                if overlay == nil, Mono.now() < deadline {
                    AXUIElementSetAttributeValue(window, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                }
                return false
            }
            let focus = InputFocus(window: window, keyboard: keyboard)
            if settling, previous?.window != window || previous?.keyboard != keyboard {
                previous = focus
                return false
            }
            ready = focus
            return true
        }
        return ok ? ready : nil
    }
}
