import AppKit
import JevCore

extension WayBack {
    /// Re-read the target just before each mutation. A stale step must never become a generic Cmd-Z.
    func apply(_ entry: Entry, redo: Bool, current: Context? = nil) async -> Bool {
        let from = redo ? entry.before : entry.after
        let to = redo ? entry.after : entry.before
        let now = current ?? Context(manual.value)
        let pid = now.app.pid
        guard from.matches(now, for: entry.reverse), LiveInput.isAllowed(), !Task.isCancelled,
              now.generation == manual.value, !Apps.keyboardIsOurs else { return false }
        let enabled: @Sendable () -> Bool = { [manual, generation = now.generation] in
            LiveInput.isAllowed() && manual.value == generation && !Task.isCancelled
        }
        if case .file(let move) = entry.reverse { return enabled() && move.restore(redo: redo) }
        if case .setting(let old, let new) = entry.reverse {
            let task = SystemTask(app: now.app, enabled: enabled)
            return (try? await task.system(redo ? new : old, expecting: redo ? old : new)) != nil
        }
        if case .minimize = entry.reverse, let win = entry.before.window {
            guard AX.bool(win, kAXMinimizedAttribute) == !redo else { return false }
            return AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, NSNumber(value: redo)) == .success
        }
        if case .reopenWindow = entry.reverse, !redo, let url = entry.before.document,
           let app = NSRunningApplication(processIdentifier: pid)?.bundleURL,
           FileManager.default.fileExists(atPath: url.path), enabled() {
            return await Apps.open(url: url, inAppAt: app)
        }
        if case .reopen = entry.reverse, now.window == nil, !redo, Browser.isBrowser(now.app.bundleId) {
            let task = SystemTask(app: now.app, enabled: enabled)
            return (try? task.key(.character("t"), [.command, .shift], pid: pid)) != nil
        }
        guard let win = now.window, InputFocus.isKey(win, pid: pid), enabled() else { return false }
        switch entry.reverse {
        case .quit where !redo:
            guard let app = NSRunningApplication(processIdentifier: pid), app.bundleIdentifier == now.app.bundleId,
                  AX.windowCount(pid: pid) == 1, AX.bool(win, kAXEditedAttribute) != true,
                  now.value == from.value, enabled() else { return false }
            return app.terminate()
        case .activate:
            guard let app = NSRunningApplication(processIdentifier: to.app.pid), app.bundleIdentifier == to.app.bundleId,
                  let target = to.window, let windows = AX.attr(AX.app(to.app.pid), kAXWindowsAttribute) as? [AXUIElement],
                  windows.contains(target), enabled() else { return false }
            return app.activate(options: []) && AXUIElementPerformAction(target, kAXRaiseAction as CFString) == .success
        case .edit, .finder:
            let verb = redo ? "Redo" : "Undo"
            if case .finder = entry.reverse {
                guard let command = Context.finderCommand(pid, verb),
                      ("Undo" + command.dropFirst(verb.count)).hashValue == entry.after.finderUndo else { return false }
            } else {
                guard now.field == entry.after.field, now.value != nil, now.value == from.value else { return false }
            }
            guard let item = MenuBar.item(pid: pid, path: ["Edit", verb]),
                  AX.bool(item, kAXEnabledAttribute) == true, enabled() else { return false }
            return AX.press(item)
        case .selectTab:
            guard let tab = to.tab, BrowserEditTask.tabButtons(pid: pid).contains(tab), enabled() else { return false }
            return AX.press(tab)
        case .back, .forward, .reopen, .closeTab, .dismiss:
            let key: Key
            let flags: Modifiers
            switch entry.reverse {
            case .back: key = .character(redo ? "]" : "["); flags = .command
            case .forward: key = .character(redo ? "[" : "]"); flags = .command
            case .dismiss where !redo: key = .named(.escape); flags = []
            case .closeTab where !redo, .reopen where redo:
                guard now.tabCount > 1, now.tab != nil, now.value == from.value, AX.bool(win, kAXEditedAttribute) != true else { return false }
                key = .character("w"); flags = .command
            case .reopen, .closeTab: key = .character("t"); flags = [.command, .shift]
            default: return false
            }
            let task = SystemTask(app: now.app, enabled: enabled)
            return (try? task.key(key, flags, pid: pid)) != nil
        case .scroll(let motion):
            if let old = to.scroll, let expected = from.scroll {
                guard old.bar == expected.bar, let value = AX.attr(old.bar, kAXValueAttribute) as? Double,
                      value == expected.value, enabled() else { return false }
                if AXUIElementSetAttributeValue(old.bar, kAXValueAttribute as CFString, NSNumber(value: old.value)) == .success {
                    return true
                }
            }
            guard motion != .edge, now.field == from.field, enabled() else { return false }
            approximate = true
            switch redo ? motion : motion.opposite {
            case .lines(let n):
                guard let frame = now.frame else { return false }
                Keys.scroll(lines: n, at: CGPoint(x: frame.center.x, y: frame.y + frame.height * 0.45))
                return true
            case .edge: return false
            case .page(let up):
                let key: NamedKey = up ? .pageUp : .pageDown
                return (try? SystemTask(app: now.app, enabled: enabled).key(.named(key), [], pid: pid)) != nil
            }
        case .frame:
            guard now.frame == from.frame, let frame = to.frame else { return false }
            var point = CGPoint(x: frame.x, y: frame.y), size = CGSize(width: frame.width, height: frame.height)
            guard let position = AXValueCreate(.cgPoint, &point), let dimensions = AXValueCreate(.cgSize, &size) else { return false }
            return AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, dimensions) == .success
                && enabled() && AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, position) == .success
        case .full:
            guard let old = to.full, now.full == from.full else { return false }
            return AXUIElementSetAttributeValue(win, "AXFullScreen" as CFString, NSNumber(value: old)) == .success
        case .closeWindow where !redo:
            guard AX.bool(win, kAXEditedAttribute) != true, now.value == from.value,
                  let button = AX.element(win, kAXCloseButtonAttribute), enabled() else { return false }
            return AX.press(button)
        default: return false
        }
    }
}
