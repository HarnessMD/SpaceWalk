import AppKit
import JevCore

extension WayBack {
    public func recover(_ command: RecoveryCommand, interrupted: UUID?, runner: ActionRunner, mark: Int) async -> String {
        switch command {
        case .stop: return "Stopped."
        case .explain:
            guard let last = past.last else { return "I haven’t done anything yet." }
            return "Last action in \(last.after.app.name): \(last.label)."
        case .back:
            let now = Context(manual.value)
            if Browser.isBrowser(now.app.bundleId) {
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
            guard let last = past.last else { return "No previous window." }
            switch last.reverse {
            case .activate, .selectTab, .quit: break
            default: return "No previous window."
            }
        case .close: return "No window to close."
        default: break
        }

        let redo = command == .redo
        var count = 1
        if case .undo(let n) = command {
            count = n
            if let interrupted, n == 1 { count = past.reversed().prefix { $0.request == interrupted }.count }
        }
        var changed = 0
        var reasons: [String] = []
        for _ in 0..<count {
            guard let entry = redo ? future.last : past.last else { break }
            guard !Task.isCancelled, await runner.mark == mark else { return "Stopped." }
            if case .unavailable = entry.reverse {
                let reason = "I can’t undo \(entry.label)."
                if !reasons.contains(reason) { reasons.append(reason) }
                if redo { break }
                past.removeLast()
                continue
            }
            guard await apply(entry, redo: redo) else {
                reasons.append("I couldn’t check the original window, field or setting.")
                break
            }
            if redo { past.append(future.removeLast()) } else { future.append(past.removeLast()) }
            changed += 1
            if changed < count { try? await Task.sleep(for: .milliseconds(120)) }
        }
        if changed > 0 { reasons.insert(redo ? "Redo requested." : "Undo requested for \(changed) step\(changed == 1 ? "" : "s").", at: 0) }
        return reasons.isEmpty ? (redo ? "Nothing to redo." : "Nothing to undo.") : reasons.joined(separator: " ")
    }
}
