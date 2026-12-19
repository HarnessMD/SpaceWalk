import AppKit
import ApplicationServices
import JevCore
import ScreenCaptureKit

extension MacPerception {
    /// Read the actual front window even if the task is pinned to another app.
    public func hardFront() async -> LiveFront? {
        // During close/Space transitions the outgoing process can still be
        // frontmost without a window. Never guess from the next window down.
        let deadline = Mono.now() + 0.55
        while !Task.isCancelled, AXIsProcessTrusted() {
            if let running = NSWorkspace.shared.frontmostApplication, running.processIdentifier != getpid() {
                guard let id = running.bundleIdentifier, !ContextStore.blocked(id) else { return nil }
                let pid = running.processIdentifier
                if Apps.hasKeyboard(pid), AX.element(AX.app(pid), kAXFocusedWindowAttribute) != nil {
                    return currentFront()
                }
            }
            guard Mono.now() < deadline else { break }
            try? await Task.sleep(for: .milliseconds(35))
        }
        return nil
    }

    private func currentFront() -> LiveFront? {
        guard let running = NSWorkspace.shared.frontmostApplication, AXIsProcessTrusted(),
              let id = running.bundleIdentifier, !ContextStore.blocked(id) else { return nil }
        let app = AppIdentity(name: running.localizedName ?? "", bundleId: id, pid: running.processIdentifier)
        guard app.pid != getpid(), Apps.hasKeyboard(app.pid),
              let window = AX.element(AX.app(app.pid), kAXFocusedWindowAttribute) else { return nil }
        let title = AX.string(window, kAXTitleAttribute)
        guard !isPrivate(app, window: window, title: title) else { return nil }
        let field = AX.focusedField(pid: app.pid)
        guard field?.secure != true else { return nil }
        var front = LiveFront(app: app, windowTitle: title, focusedRole: field?.role)
        if Browser.isBrowser(id) {
            front.browserWindow = browserIdentity(window)
            front.tabs = BrowserEditTask.tabButtons(pid: app.pid).prefix(30).compactMap {
                AX.string($0, kAXTitleAttribute) ?? AX.string($0, kAXDescriptionAttribute)
            }
        }
        front.openApps = NSWorkspace.shared.runningApplications.compactMap {
            guard $0.activationPolicy == .regular, let bundle = $0.bundleIdentifier,
                  !ContextStore.blocked(bundle) else { return nil }
            return $0.localizedName
        }.sorted()
        if let focused = AX.focusedElement(pid: app.pid),
           let owner = AX.element(focused, kAXWindowAttribute), CFEqual(owner, window),
           AX.string(focused, kAXSubroleAttribute) != kAXSecureTextFieldSubrole {
            front.selection = AX.string(focused, kAXSelectedTextAttribute).map { String($0.prefix(3000)) }
        }
        return front
    }

    /// A single matching window only. Never fall back to a display capture, including on a permission error.
    public func hardPicture(_ expected: LiveFront) async -> HardPicture? {
        func matchesFront() -> Bool {
            guard let front = currentFront() else { return false }
            return front.sameWindow(as: expected) && front.focusedRole == expected.focusedRole
        }
        guard LiveBrainSettings.vision, Permissions.screenRecording() == .authorized,
              let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true),
              matchesFront(), let title = expected.windowTitle, !title.isEmpty,
              let window = AX.focusedWindow(AX.app(expected.app.pid)), let bounds = AX.frame(window) else { return nil }
        let matches = content.windows.filter {
            $0.owningApplication?.processID == expected.app.pid && $0.title == title && $0.windowLayer == 0 &&
            $0.frame == CGRect(x: bounds.x, y: bounds.y, width: bounds.width, height: bounds.height)
        }
        guard matches.count == 1, let match = matches.first, bounds.width > 0, bounds.height > 0 else { return nil }
        func safe() -> Bool {
            guard matchesFront(), let current = AX.focusedWindow(AX.app(expected.app.pid)),
                  CFEqual(current, window), AX.frame(current) == bounds else { return false }
            let walk = AXWalker.walk(pid: expected.app.pid, window: current)
            return !walk.cutShort && !walk.truncated && !walk.hasSecureField
        }
        guard safe() else { return nil }
        let config = SCStreamConfiguration()
        let scale = min(1, 1440 / max(bounds.width, bounds.height))
        config.width = max(1, Int(bounds.width * scale))
        config.height = max(1, Int(bounds.height * scale))
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        let filter = SCContentFilter(desktopIndependentWindow: match)
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config),
              !Task.isCancelled, safe(), LiveBrainSettings.vision else { return nil }
        guard let jpeg = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.75]) else { return nil }
        return HardPicture(jpeg: jpeg, frame: bounds, width: image.width, height: image.height)
    }
}
