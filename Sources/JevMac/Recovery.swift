import AppKit
import JevCore

extension WayBack {
    enum Route { case history, frontApp, blocked }

    static func route(_ command: RecoveryCommand, last: Reverse?, matches: Bool, browser: Bool) -> Route {
        switch command {
        case .undo(1): return last == nil ? .frontApp : .history
        case .back:
            if case .unavailable = last { return .blocked }
            guard matches else { return .blocked }
            if browser { return .history }
            switch last {
            case .quit, .activate, .selectTab: return .history
            default: return .frontApp
            }
        default: return .history
        }
    }

    public func recover(_ command: RecoveryCommand, interrupted: UUID?, runner: ActionRunner, mark: Int) async -> String? {
        if command != .stop { await waitForSettlement() }
        guard !Task.isCancelled, await runner.mark == mark else { return "Stopped." }
        switch command {
        case .stop: return "Stopped."
        case .explain:
            guard let last = past.last else { return "I haven’t done anything yet." }
            return "Last action in \(last.after.app.name): \(last.label)."
        case .back:
            let now = Context(manual.value)
            let browser = Browser.isBrowser(now.app.bundleId)
            let matches = past.last.map { $0.after.matches(now, for: $0.reverse) } ?? true
            switch Self.route(command, last: past.last?.reverse, matches: matches, browser: browser) {
            case .blocked:
                if let last = past.last, case .unavailable = last.reverse { return "I can’t undo \(last.label)." }
                return "The window, tab or field changed. I stopped there."
            case .frontApp: return nil
            case .history: break
            }
            if browser {
                guard now.safe, let window = now.window, InputFocus.isKey(window, pid: now.app.pid),
                      LiveInput.isAllowed(), await runner.mark == mark else { return "The browser window changed." }
                let task = SystemTask(app: now.app, enabled: { [manual, generation = now.generation] in
                    LiveInput.isAllowed() && manual.value == generation
                })
                do {
                    try task.key(.character("["), .command, pid: now.app.pid)
                    try? await Task.sleep(for: .milliseconds(125))
                    past.append(Entry(request: UUID(), label: "Go back", before: now, after: Context(manual.value), reverse: .forward))
                    if past.count > 50 { past.removeFirst() }
                    future.removeAll()
                    return "Back requested."
                } catch { return "I couldn’t go back." }
            }
            guard let last = past.last else { return nil }
            switch last.reverse {
            case .activate, .selectTab: break
            case .quit:
                let switchBack = Entry(request: last.request, label: last.label, before: last.before, after: last.after, reverse: .activate)
                guard await runner.mark == mark, await apply(switchBack, redo: false) else { return "No previous window." }
                past.removeLast()
                future.append(switchBack)
                return "Requested the previous window."
            default: return nil
            }
        case .close:
            guard let index = past.lastIndex(where: { entry in
                switch entry.reverse {
                case .closeWindow, .closeTab, .dismiss, .quit: true
                default: false
                }
            }) else { return "I haven’t opened anything I can close." }
            var entry = past[index]
            if case .quit = entry.reverse {
                // Closing the new window is different from undoing the launch.
                entry = Entry(request: entry.request, label: entry.label, before: entry.before, after: entry.after, reverse: .closeWindow)
            }
            guard await runner.mark == mark, await apply(entry, redo: false) else {
                return "The window or field changed. I left it open."
            }
            past.remove(at: index)
            future.removeAll()
            return "Close requested."
        default: break
        }

        let redo = command == .redo
        var count = 1
        if case .undo(let n) = command {
            if interrupted == nil, Self.route(command, last: past.last?.reverse, matches: true, browser: false) == .frontApp {
                return nil
            }
            count = n
            if let interrupted, n == 1 { count = past.reversed().prefix { $0.request == interrupted }.count }
        }
        approximate = false
        var changed = 0
        var reasons: [String] = []
        for _ in 0..<count {
            guard let entry = redo ? future.last : past.last else { break }
            guard !Task.isCancelled, await runner.mark == mark else { return "Stopped." }
            if case .unavailable = entry.reverse {
                let reason = "I can’t undo \(entry.label)."
                if !reasons.contains(reason) { reasons.append(reason) }
                break
            }
            if case .reopenWindow = entry.reverse, !redo {
                if await apply(entry, redo: false) {
                    changed += 1
                    try? await Task.sleep(for: .milliseconds(120))
                } else {
                    reasons.append("I couldn’t reopen the closed window.")
                    break
                }
                past.removeLast()
                continue
            }
            let source = redo ? entry.before : entry.after
            let current = Context(manual.value)
            guard source.matches(current, for: entry.reverse) else {
                reasons.append("The window, tab or field changed. I stopped there.")
                break
            }
            guard await runner.mark == mark, await apply(entry, redo: redo, current: current) else {
                reasons.append("I couldn’t check the original window, field or setting.")
                break
            }
            if redo { past.append(future.removeLast()) } else { future.append(past.removeLast()) }
            changed += 1
            if changed < count { try? await Task.sleep(for: .milliseconds(120)) }
        }
        if changed > 0 && approximate { reasons.insert("Done, not checked.", at: 0) }
        else if changed > 0 { reasons.insert(redo ? "Redo requested." : "Undo requested for \(changed) step\(changed == 1 ? "" : "s").", at: 0) }
        return reasons.isEmpty ? (redo ? "Nothing to redo." : "Nothing to undo.") : reasons.joined(separator: " ")
    }
}
