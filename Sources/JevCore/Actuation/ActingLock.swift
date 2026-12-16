import Synchronization

/// One actor at a time (#69). The voice loop and the panel's runner act on the same Mac, so they
/// share this lock: whoever holds it acts, and the other is refused with a plain sentence.
///
/// - The voice session holds it for one dispatch.
/// - The panel holds it for a whole request, from submit (or Resume) until the loop has finished.
///
/// The voice side's pause, kill phrase and mouse corner all go through `CommandSession.cancelAll`,
/// which calls `stopOthers`. So they reach the panel too: a pause pauses its task, and the others
/// stop it. A takeover needs nothing here. Only one side acts at a time, and the panel's runner
/// already pauses on the user's input.
public final class ActingLock: Sendable {
    public enum Party: String, Sendable { case voice, panel }
    public typealias Stop = @Sendable (CancelReason) async -> Void

    private struct State {
        var holder: Party?
        var depth = 0
        var stops: [Party: Stop] = [:]
    }
    private let state = Mutex(State())

    public init() {}

    public var holder: Party? { state.withLock { $0.holder } }

    /// True when `who` may act now. The same party may take it again (two panel requests in a
    /// row); each take needs its own `release`.
    public func acquire(_ who: Party) -> Bool {
        state.withLock { s in
            if let h = s.holder, h != who { return false }
            s.holder = who
            s.depth += 1
            return true
        }
    }

    public func release(_ who: Party) {
        state.withLock { s in
            guard s.holder == who else { return }
            s.depth -= 1
            if s.depth <= 0 { s.holder = nil; s.depth = 0 }
        }
    }

    /// How `who` is stopped when the other side pauses or stops.
    public func register(_ who: Party, stop: @escaping Stop) {
        state.withLock { $0.stops[who] = stop }
    }

    /// The pause, the kill phrase or the mouse corner, heard on `who`'s side: stop the other side too.
    public func stopOthers(than who: Party, _ why: CancelReason) async {
        let others = state.withLock { s in s.stops.filter { $0.key != who }.map(\.value) }
        for stop in others { await stop(why) }
    }

    /// The sentence for `who` when the other side holds the lock.
    public static func refusal(_ who: Party) -> String {
        switch who {
        case .voice: "I'm doing a task from the panel, so I didn't do that."
        case .panel: "I'm doing what you said, so I didn't start this."
        }
    }
}
