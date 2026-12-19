import Foundation
import JevCore
@testable import JevMac
import Synchronization
import Testing

extension VoiceRequestTests {
    private static func result(_ confidence: Double) -> PickerResult {
        PickerResult(bestId: "file.open", confidence: confidence, noneProbability: 1 - confidence,
                     multi: 0, shortlist: [], slots: [:], ms: 1)
    }

    @Test func addressAndWake() {
        #expect(SpokenCommand.addressed("Space walk, a mystery").request == "a mystery")
        #expect(SpokenCommand.addressed("a mystery SpaceWalk").request == "a mystery")
        #expect(SpokenCommand.addressed("SpaceWalk").named)
        #expect(SpokenCommand.addressed("SpaceWalk").request == nil)
        #expect(SpokenCommand.isWake("Hey Space Walk, wake up!"))
        #expect(!SpokenCommand.isWake("wake up"))
        #expect(!SpokenCommand.isWake("SpaceWalk wake up and open Notes"))
        #expect(!SpokenCommand.confident(nil))
        #expect(!SpokenCommand.confident(Self.result(0.55)))
        #expect(SpokenCommand.likely(Self.result(0.9)))
        #expect(!SpokenCommand.confident(Self.result(0.949)))
        #expect(SpokenCommand.confident(Self.result(0.95)))
        var none = Self.result(1)
        none.routeHead = .some(.none)
        #expect(!SpokenCommand.confident(none))
    }

    @Test func restrictedVoiceAndDeviceRecovery() async throws {
        let words = Words(), replacement = Words(), heard = Heard()
        let screens = LiveElementsTests.Screens([LiveElementsTests.screen("s1", pid: 7, elements: ["e1"])])
        let session = CommandSession(decider: Asked(), perception: screens, executor: MacExecutor(mode: .dryRun),
                                     log: RunLog.discarding()) { _ in }
        let picks = Mutex(0), wakes = Mutex(0), hints = Mutex<[String]>([])
        let loop = VoiceLoop(provider: words, audio: AudioInput(), session: session, tickMs: 10,
                             replacement: { _ in replacement },
                             onRequest: { text in heard.requests.withLock { $0.append(text) } },
                             needsName: { true },
                             onWake: { wakes.withLock { $0 += 1 } },
                             pick: { _ in picks.withLock { $0 += 1 }; return Self.result(1) },
                             notice: { text in hints.withLock { $0.append(text) } })
        try await loop.start()
        func say(_ text: String, via source: Words) async throws {
            source.say(text, isFinal: true)
            try await Task.sleep(for: .milliseconds(950))
        }
        let sound = Mono.now()
        await loop.handle(level: AudioLevel(at: sound, rms: 0.2))
        #expect(loop.recoveryReason(now: sound + 4.99) == nil)
        #expect(loop.recoveryReason(now: sound + 5) == "no_transcript")
        loop.sleep(true)
        try await say("SpaceWalk open Notes", via: words)
        try await say("SpaceWalk wake up", via: words)
        #expect(loop.recoveryReason(now: sound + 6) == nil)
        #expect(wakes.withLock { $0 } == 1)
        loop.sleep(false)
        loop.requireName(true)
        loop.answered()
        try await say("open Notes", via: words)
        #expect(heard.requests.withLock { $0.isEmpty })
        #expect(picks.withLock { $0 } == 0)
        try await say("SpaceWalk open Notes", via: words)
        loop.requireName(false)
        loop.answered(at: Mono.now() - 9)
        try await say("open Notes", via: words)
        #expect(hints.withLock { $0 } == ["Say SpaceWalk first"])
        loop.answered()
        try await say("a mystery", via: words)
        #expect(picks.withLock { $0 } == 2)
        loop.deviceChanged()
        #expect(loop.recoveryReason(now: Mono.now()) == "input_changed")
        try await loop.recover()
        #expect(loop.recoveryReason(now: Mono.now()) == nil)
        try await say("SpaceWalk open Mail", via: replacement)
        #expect(heard.requests.withLock { $0 } == ["open Notes", "a mystery", "open Mail"])
        await loop.stop()
    }
}
