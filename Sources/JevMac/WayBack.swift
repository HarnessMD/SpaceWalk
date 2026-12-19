import AppKit
import JevCore
import Synchronization

/// Owned by one panel session. Only the synchronous input tap writes this counter.
public final class ManualInput: Sendable {
    private let generation = Mutex(0)
    var value: Int { generation.withLock { $0 } }
    public func observe(_ event: InputObservation) {
        guard !event.isOurs, event.targetPid != ProcessInfo.processInfo.processIdentifier,
              [.keyDown, .mouseDown, .scroll].contains(event.kind) else { return }
        generation.withLock { $0 &+= 1 }
    }
}

public actor WayBack: ActionHistory {
    public nonisolated let manual = ManualInput()
    struct Context {
        let app: AppIdentity
        let window: AXUIElement?
        let field: AXUIElement?
        let value: Int?
        let title: Int?
        let generation: Int

        init(_ generation: Int) {
            self.generation = generation
            let front = Apps.frontmost()
            app = front
            window = front.pid > 0 ? AX.focusedWindow(AX.app(front.pid)) : nil
            title = window.flatMap { AX.string($0, kAXTitleAttribute)?.hashValue }
            let focused = front.pid > 0 ? AX.focusedElement(pid: front.pid) : nil
            field = focused
            value = focused.flatMap { AX.string($0, kAXValueAttribute)?.hashValue }
        }
    }

    struct Entry {
        let request: UUID
        let label: String
        let before: Context
        let after: Context
    }
    var past: [Entry] = []
    var future: [Entry] = []
    private var pending: Context?
    private var active: UUID?

    public func prepare(_ action: Action, on screen: Observation) {
        active = HistoryScope.request
        pending = screen.unavailable || screen.blackedOut || screen.focusedField?.secure == true
            ? nil : Context(manual.value)
    }

    public func finish(_ action: Action, result: ExecutionOutcome) {
        defer { pending = nil }
        guard result.result.status == .acknowledged else { return }
        future.removeAll()
        guard let before = pending, let active else { return }
        let after = Context(manual.value)
        past.append(Entry(request: active, label: action.kind, before: before, after: after))
        if past.count > 50 { past.removeFirst() }
    }
}
