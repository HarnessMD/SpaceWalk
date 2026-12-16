import Foundation
import Synchronization
import Testing
@testable import JevCore

/// Issue #69: the voice loop and the panel's runner act one at a time, and the voice side's
/// pause, kill phrase and mouse corner reach the panel. Fakes only; nothing is posted.
@Suite struct ActingLockTests {
    typealias Collector = SessionReplayTests.Collector

    func drain(_ session: CommandSession) async {
        for _ in 0..<200 {
            await Task.yield()
            if await session.isIdle { for _ in 0..<3 { await Task.yield() }; if await session.isIdle { return } }
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    /// Runs the fake executor, and on the way tries to start a panel request.
    final class Probe: Executing, Sendable {
        let inner: FakeExecutor
        let lock: ActingLock
        let panelGotIn = Mutex<[Bool]>([])
        init(_ inner: FakeExecutor, _ lock: ActingLock) { self.inner = inner; self.lock = lock }
        func execute(_ candidate: Candidate, observation: Observation) async -> ExecutionOutcome {
            let took = lock.acquire(.panel)
            if took { lock.release(.panel) }
            panelGotIn.withLock { $0.append(took) }
            return await inner.execute(candidate, observation: observation)
        }
    }

    final class Reasons: Sendable {
        let all = Mutex<[CancelReason]>([])
        func add(_ r: CancelReason) { all.withLock { $0.append(r) } }
        var list: [CancelReason] { all.withLock { $0 } }
    }

    func refusals(_ events: [SessionEvent]) -> [String] {
        events.compactMap { if case .executed(_, let o) = $0, o.result.status == .failed { return o.result.detail } else { return nil } }
    }

    @Test func oneHolderAtATime() {
        let lock = ActingLock()
        #expect(lock.acquire(.panel))
        #expect(lock.acquire(.panel), "two panel requests in a row")
        #expect(!lock.acquire(.voice))
        lock.release(.panel)
        #expect(!lock.acquire(.voice), "the first panel request is still running")
        lock.release(.panel)
        #expect(lock.holder == nil)
        #expect(lock.acquire(.voice))
        lock.release(.panel)   // not the holder: ignored
        #expect(lock.holder == .voice)
    }

    /// Both try to act. While a panel request runs, a voice command is refused in a plain sentence
    /// and nothing runs. While a voice command runs, the panel can't start. Once the panel is done,
    /// voice acts again.
    @Test func voiceAndThePanelNeverActAtOnce() async {
        let clock = ManualClock()
        let perception = FakePerception()
        let lock = ActingLock()
        let probe = Probe(FakeExecutor(perception: perception), lock)
        let events = Collector()
        let session = CommandSession(decider: FakeJev(), perception: perception, executor: probe, log: RunLog.discarding(),
                                     clock: clock, lock: lock, onEvent: { events.add($0) })

        #expect(lock.acquire(.panel), "a panel request is running")
        await session.handleTranscript(TranscriptRevision(utteranceId: "u1", text: "open the notes app", isFinal: true, at: 0))
        await drain(session)
        #expect(probe.inner.summaries.isEmpty, "voice did nothing while the panel acted")
        #expect(refusals(events.all) == [ActingLock.refusal(.voice)])

        lock.release(.panel)
        clock.advance(ms: 2000)
        await session.handleTranscript(TranscriptRevision(utteranceId: "u2", text: "open the finder app", isFinal: true, at: clock.now()))
        await drain(session)
        #expect(probe.inner.summaries.contains { $0.lowercased().contains("finder") }, "voice acts once the panel is done")
        #expect(probe.panelGotIn.withLock { $0 } == [false], "the panel could not start while voice acted")
        #expect(lock.holder == nil)
    }

    @Test func voicesPauseStopAndCornerReachThePanel() async {
        let perception = FakePerception()
        let lock = ActingLock()
        let reasons = Reasons()
        lock.register(.panel) { reasons.add($0) }
        let session = CommandSession(decider: FakeJev(), perception: perception, executor: FakeExecutor(perception: perception),
                                     log: RunLog.discarding(), lock: lock)
        await session.handleTranscript(TranscriptRevision(utteranceId: "u1", text: "stop", isFinal: true, at: 0))
        await session.cancelAll(.paused)
        await session.cancelAll(.mouseCorner)
        #expect(reasons.list == [.killPhrase, .paused, .mouseCorner])
    }

    @Test func thePanelsOwnStopIsNotSentBackToIt() async {
        let lock = ActingLock()
        let reasons = Reasons()
        lock.register(.panel) { reasons.add($0) }
        await lock.stopOthers(than: .panel, .killPhrase)
        #expect(reasons.list.isEmpty)
    }
}
