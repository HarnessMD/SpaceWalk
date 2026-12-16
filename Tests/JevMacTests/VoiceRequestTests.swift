import Foundation
import Synchronization
import Testing
@testable import JevCore
@testable import JevMac

/// Speech to the agent panel: what is said while the key is held goes to `onRequest` once, on release.
/// No microphone and no recognizer: the words are fed in.
@Suite struct VoiceRequestTests {
    final class Words: SpeechProvider {
        let name = "words"
        let events: AsyncStream<SpeechEvent>
        private let feed: AsyncStream<SpeechEvent>.Continuation
        init() { (events, feed) = AsyncStream.makeStream() }
        func start() async throws {}
        func commitSegment() async {}
        func stop() async { feed.finish() }
        func say(_ text: String, isFinal: Bool = false) {
            feed.yield(.transcript(TranscriptEvent(at: Mono.now(), segment: 0, committedText: "", volatileText: text, isFinal: isFinal, segmentText: text)))
        }
    }
    final class Asked: JevDeciding {
        let count = Mutex(0)
        func systemOne(state: JSONValue, questions: [String: Question], model: String?) async throws -> JevResponse {
            count.withLock { $0 += 1 }
            throw JevError.missingAPIKey("none")
        }
    }
    final class Heard: Sendable {
        let requests = Mutex<[String]>([]), cancels = Mutex(0)
    }

    static func make(gapMs: Int = 1500) async throws -> (VoiceLoop, Words, Asked, Heard) {
        let words = Words(), asked = Asked(), heard = Heard()
        let screens = LiveElementsTests.Screens([LiveElementsTests.screen("s1", pid: 7, elements: ["e1"])])
        let session = CommandSession(decider: asked, perception: screens, executor: MacExecutor(mode: .dryRun), log: RunLog.discarding()) { e in
            if case .cancelled = e { heard.cancels.withLock { $0 += 1 } }
        }
        let loop = VoiceLoop(provider: words, audio: AudioInput(), session: session, utteranceGapMs: gapMs, tickMs: 10,
                             onRequest: { text in heard.requests.withLock { $0.append(text) } })
        try await loop.start()
        await loop.setHoldToTalk(true)
        return (loop, words, asked, heard)
    }

    /// Waits until the loop has taken in `text`, which arrives through a stream.
    static func until(_ loop: VoiceLoop, hears text: String) async {
        for _ in 0..<500 where loop.status.text != text { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(loop.status.text == text)
    }

    @Test func oneHoldIsOneRequestAndTheSessionDecidesNothing() async throws {
        let (loop, words, asked, heard) = try await Self.make()
        await loop.holdBegan()
        words.say("make a new")
        words.say("make a new note")
        await Self.until(loop, hears: "make a new note")
        #expect(heard.requests.withLock { $0 } == [], "not before the key comes up")
        await loop.holdEnded(drainMs: 0)
        #expect(heard.requests.withLock { $0 } == ["make a new note"])
        #expect(asked.count.withLock { $0 } == 0)
        await loop.stop()
    }

    @Test func aPauseWhileHoldingLosesNothing() async throws {
        let (loop, words, _, heard) = try await Self.make(gapMs: 20)
        await loop.holdBegan()
        words.say("open notes", isFinal: true)
        await Self.until(loop, hears: "open notes")
        try await Task.sleep(for: .milliseconds(600))   // longer than the gap and the quiet window
        words.say("and make a list")
        await Self.until(loop, hears: "open notes and make a list")
        await loop.holdEnded(drainMs: 0)
        #expect(heard.requests.withLock { $0 } == ["open notes and make a list"])
        await loop.stop()
    }

    @Test func stopIsNeverARequest() async throws {
        let (loop, words, _, heard) = try await Self.make()
        let before = heard.cancels.withLock { $0 }
        await loop.holdBegan()
        words.say("stop")
        await Self.until(loop, hears: "stop")
        for _ in 0..<500 where heard.cancels.withLock({ $0 }) == before { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(heard.cancels.withLock { $0 } > before, "at once, while the key is still held")
        await loop.holdEnded(drainMs: 0)
        #expect(heard.requests.withLock { $0 } == [])
        await loop.stop()
    }
}
