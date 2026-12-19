import Foundation
import Synchronization

/// The last half minute of the microphone, in memory only, so that the live brain can hear the phrase itself. It is
/// read once, for a request the checks on this Mac have accepted and no local rule could do. Nothing else leaves it.
public final class VoiceTape: Sendable {
    public static let rate = 24_000
    static let keep = 30.0
    /// A pause this long ends a phrase (`VoiceLoop.phraseQuietMs`).
    static let pause = 0.7

    private struct Chunk { var at: Double, seconds: Double, loud: Bool, pcm: Data }
    private let chunks = Mutex<[Chunk]>([])
    public init() {}

    /// - Parameter at: when its last sample was heard, on the `Mono` clock.
    public func add(_ pcm: Data, loud: Bool, at: Double = Mono.now()) {
        let seconds = Double(pcm.count / 2) / Double(Self.rate)
        chunks.withLock { c in
            c.append(Chunk(at: at, seconds: seconds, loud: loud, pcm: pcm))
            if let first = c.firstIndex(where: { $0.at > at - Self.keep }), first > 0 { c.removeFirst(first) }
        }
    }

    public func clear() { chunks.withLock { $0 = [] } }

    /// The phrase that ended at `end`, and the tape is empty after it. It goes back to where the microphone opened or
    /// the last pause, and never further: what was said before that was not for SpaceWalk. Nil when nothing was heard.
    /// - Parameter held: the talk key was down for all of it, so a pause ends nothing.
    func take(endingAt end: Double, held: Bool) -> Data? {
        chunks.withLock { c in
            defer { c = [] }
            var from = c.endIndex, quiet = 0.0, heard = false, later: Chunk?
            let until = c.lastIndex { $0.at - $0.seconds <= end + 0.35 } ?? -1
            guard until >= 0 else { return nil }
            for i in stride(from: until, through: 0, by: -1) {
                let chunk = c[i]
                // A gap: the microphone was off in between.
                if let later, later.at - later.seconds - chunk.at > 0.3 { break }
                quiet = chunk.loud ? 0 : quiet + chunk.seconds
                if chunk.loud { heard = true }
                if !held, heard, quiet >= Self.pause { break }
                from = i; later = chunk
            }
            guard heard, from <= until else { return nil }
            return c[from...until].reduce(into: Data()) { $0.append($1.pcm) }
        }
    }
}
