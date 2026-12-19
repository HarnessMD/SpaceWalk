import AppKit
import JevCore

extension SystemTask {
    func window(_ flow: SystemWorkflow) async throws {
        let pid = app.pid, root = AX.app(pid)
        let failure = SystemFailure("window", "I couldn’t verify the requested window.")
        switch flow {
        case .mission:
            func visible() -> Bool {
                guard let dock = Apps.running(bundleId: "com.apple.dock") else { return false }
                return AX.find(in: AX.app(dock.processIdentifier)) { element, _ in
                    AX.string(element, kAXIdentifierAttribute) == "mc" || label(element) == "Mission Control" && AX.string(element, kAXRoleAttribute) == kAXGroupRole
                } != nil
            }
            if !visible() { try key(.named(.up), .control, binding: 32) }
            try await wait("mission", "Mission Control didn’t appear.", until: visible)
            return
        case .space(let side):
            let before = desktopWindows()
            try key(.named(side == .left ? .left : .right), .control, binding: side == .left ? 79 : 81)
            try await Task.sleep(for: .milliseconds(350))
            try await wait("space", "I couldn’t verify a desktop change.") { desktopWindows() != before }
            return
        case .hide:
            guard let running = NSRunningApplication(processIdentifier: pid) else { throw failure }
            try key(.character("h"), .command, pid: pid)
            try await wait("hide", "The app didn’t hide.") { running.isHidden }
            return
        case .window(let title), .restore(let title):
            let matches = windows(pid).filter { AX.string($0, kAXTitleAttribute)?.localizedCaseInsensitiveCompare(title) == .orderedSame }
            guard matches.count == 1, let target = matches.first else { throw failure }
            try check(pid)
            if case .restore = flow {
                guard AX.bool(target, kAXMinimizedAttribute) == true,
                      AXUIElementSetAttributeValue(target, kAXMinimizedAttribute as CFString, kCFBooleanFalse) == .success else { throw failure }
            }
            guard AXUIElementPerformAction(target, kAXRaiseAction as CFString) == .success else { throw failure }
            try await wait("raise", failure.detail) { AX.focusedWindow(root) == target && AX.bool(target, kAXMinimizedAttribute) != true }
            return
        default: break
        }
        guard let window = AX.focusedWindow(root), AX.string(window, kAXSubroleAttribute) == kAXStandardWindowSubrole,
              !(AX.children(window).contains { AX.string($0, kAXRoleAttribute) == kAXSheetRole }) else { throw failure }
        switch flow {
        case .close:
            guard AX.bool(window, "AXEdited") != true else {
                throw SystemFailure("unsaved", "That window has unsaved changes.")
            }
            // Never substitute Command-W (that closes a tab in a browser).
            try press(AX.element(window, kAXCloseButtonAttribute), pid: pid)
            do {
                try await wait("close", "The window didn’t close.") {
                    if NSRunningApplication(processIdentifier: pid)?.isTerminated != false { return true }
                    guard let after = AX.attr(root, kAXWindowsAttribute) as? [AXUIElement] else { return false }
                    return !after.contains(window)
                }
            } catch is SystemFailure {
                // A missing list is not evidence that the close failed.
                guard let after = AX.attr(root, kAXWindowsAttribute) as? [AXUIElement] else { throw UncheckedInput() }
                if after.contains(window) { throw SystemFailure("close", "The window didn’t close.") }
            }
        case .minimize:
            try key(.character("m"), .command, pid: pid)
            try await wait("minimize", failure.detail) { AX.bool(window, kAXMinimizedAttribute) == true }
        case .full, .exit:
            guard let current = AX.bool(window, "AXFullScreen") else { throw failure }
            let desired = flow == .full
            if desired != current { try key(.character("f"), [.control, .command], pid: pid) }
            try await wait("full_screen", failure.detail) { AX.bool(window, "AXFullScreen") == desired }
        case .center, .tile:
            guard let initial = AX.frame(window) else { throw failure }
            let frame = await MainActor.run { () -> CGRect? in
                guard let height = NSScreen.screens.first?.frame.height else { return nil }
                let point = CGPoint(x: initial.center.x, y: height - initial.center.y)
                guard let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) else { return nil }
                let rect = screen.visibleFrame
                return CGRect(x: rect.minX, y: height - rect.maxY, width: rect.width, height: rect.height)
            }
            guard let frame else { throw failure }
            let name = flow == .center ? "Center" : flow == .tile(.left) ? "Left" : "Right"
            let menu = AX.menuItem(pid: pid, menu: "Window", item: "Move & Resize")
            let item = menu.flatMap { AX.children($0).flatMap(AX.children).first { label($0) == name } }
            try press(item ?? AX.menuItem(pid: pid, menu: "Window", item: name), pid: pid)
            try await wait("tile", "The window didn’t move into place.") {
                guard let result = AX.frame(window) else { return false }
                if flow == .center { return abs(result.center.x - frame.midX) < 24 && abs(result.center.y - frame.midY) < 24 }
                let edge = flow == .tile(.left) ? frame.minX : frame.midX
                return abs(result.x - edge) < 32 && abs(result.width - frame.width / 2) < 48 && abs(result.height - frame.height) < 48
            }
        default: throw failure
        }
    }

    private func desktopWindows() -> Set<Int> {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return Set(list.compactMap { $0[kCGWindowLayer as String] as? Int == 0 ? $0[kCGWindowNumber as String] as? Int : nil })
    }

    func clipboard(_ flow: SystemWorkflow) async throws {
        let pid = app.pid, board = NSPasteboard.general
        let failure = SystemFailure("selection", "I couldn’t verify the edit.")
        guard !Config.denyApps.contains(app.bundleId), AX.focusedField(pid: pid)?.secure == false,
              let field = AX.focusedElement(pid: pid), let before = AX.string(field, kAXValueAttribute) as NSString?,
              let range = AX.selectedRange(field), range.location >= 0, range.length >= 0,
              range.location <= before.length, range.length <= before.length - range.location else { throw failure }
        let selection = NSRange(location: range.location, length: range.length)
        let count = board.changeCount
        let replacement: String
        if flow == .cut {
            guard selection.length > 0 else { throw failure }
            replacement = ""
            try key(.character("x"), .command, pid: pid)
        } else {
            guard let text = board.string(forType: .string), !text.isEmpty else { throw failure }
            replacement = text
            let item = ["Paste and Match Style", "Paste as Plain Text", "Paste and Match Formatting"].compactMap {
                AX.menuItem(pid: pid, menu: "Edit", item: $0)
            }.first
            try press(item, pid: pid)
        }
        let expected = before.replacingCharacters(in: selection, with: replacement)
        try await wait("clipboard", failure.detail) {
            AX.focusedElement(pid: pid) == field && AX.string(field, kAXValueAttribute) == expected &&
                (flow != .cut || (board.changeCount != count && board.string(forType: .string) == before.substring(with: selection)))
        }
    }
}
