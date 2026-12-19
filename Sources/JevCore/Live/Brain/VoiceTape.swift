import Foundation
import Synchronization

/// What was said while the talk key was down, in memory only, so that the live brain can hear the request itself. It
/// records from key-down to just after key-up and at no other time: hands-free the room is never kept, and a request
/// goes out as its words alone. It is read once, for a request that no local rule could do.
public final class VoiceTape: Sendable {
    public static let rate = 24_000
    static let keep = 30.0
    /// Sound still on its way when the key comes up.
    static let tail = 0.35
    /// The one microphone's.
    public static let microphone = VoiceTape()

    private struct Chunk { var at: Double, loud: Bool, pcm: Data }
    private struct State { var chunks: [Chunk] = [], from: Double?, until: Double? }
    private let state = Mutex(State())
    public init() {}

    /// The talk key went down. What an earlier hold left is gone.
    public func open(at now: Double = Mono.now()) { state.withLock { $0 = State(from: now) } }
    /// The talk key came up.
    public func shut(at now: Double = Mono.now()) { state.withLock { if $0.from != nil, $0.until == nil { $0.until = now + Self.tail } } }
    public func clear() { state.withLock { $0 = State() } }

    /// Whether a sample heard now belongs to a hold.
    public func wants(_ at: Double = Mono.now()) -> Bool {
        state.withLock { s in s.from.map { at >= $0 && at <= s.until ?? .infinity } ?? false }
    }

    /// - Parameter at: when its last sample was heard, on the `Mono` clock.
    public func add(_ pcm: Data, loud: Bool, at: Double = Mono.now()) {
        let seconds = Double(pcm.count / 2) / Double(Self.rate)
        state.withLock { s in
            // A buffer that began before the key went down has the room in it.
            guard let from = s.from, at - seconds >= from - 0.02, at <= s.until ?? .infinity else { return }
            s.chunks.append(Chunk(at: at, loud: loud, pcm: pcm))
            if let first = s.chunks.firstIndex(where: { $0.at > at - Self.keep }), first > 0 { s.chunks.removeFirst(first) }
        }
    }

    /// The hold, and the tape is empty after it. Nil when nothing was heard in it.
    func take() -> Data? {
        state.withLock { s in
            defer { s = State() }
            guard s.chunks.contains(where: \.loud) else { return nil }
            return s.chunks.reduce(into: Data()) { $0.append($1.pcm) }
        }
    }
}
