import ApplicationServices
import Synchronization
import Testing
@testable import JevCore
@testable import JevMac

/// The typed path end to end with fakes: the panel's instruction reaches the loop, the loop and
/// the runner share one perception, and the loop's closing sentence reaches the panel. The sink
/// records; nothing is posted.
@MainActor
struct TypedPanelTests {
    struct NoAnswer: Decider {
        let name = "none"
        let capabilities = DeciderCapabilities(nativeMultiQuestion: false, acceptsImages: false, hosted: false)
        func decide(_ batch: DecisionBatch) async throws -> StepDecisions { throw DeciderError.unavailable("test") }
    }

    final class Forwarded: Sendable {
        let events = Mutex<[SessionEvent]>([])
        func add(_ e: SessionEvent) { events.withLock { $0.append(e) } }
        var all: [SessionEvent] { events.withLock { $0 } }
    }

    @Test func theLoopsClosingSentenceReachesThePanel() async {
        let screens = LiveElementsTests.Screens([LiveElementsTests.screen("s1", pid: 7, elements: ["e1"])])
        let forwarded = Forwarded()
        let panel = TypedPanel(perception: screens, decider: NoAnswer(), inner: nil, sink: RecordingEventSink(),
                               onEvent: { forwarded.add($0) })
        panel.host.submit("make it bold")
        await panel.host.pending?.value
        for _ in 0..<20 { await Task.yield() }
        await panel.host.sync()
        #expect(panel.host.notice == "I couldn't decide what to do next, so I stopped.")
        #expect(forwarded.all.contains(.notice("I couldn't decide what to do next, so I stopped.")), "RunUI gets the loop's events too")
        #expect(panel.perception.targetPid == 7, "the loop looked through the shared perception")
        #expect(await panel.host.runner.state == .ready)
    }

    @Test func aNoticeAfterATakeoverIsNotShown() async {
        let screens = LiveElementsTests.Screens([LiveElementsTests.screen("s1", pid: 7, elements: ["e1"])])
        let panel = TypedPanel(perception: screens, decider: NoAnswer(), inner: nil, sink: RecordingEventSink())
        await panel.host.runner.takeOver()
        await panel.host.sync()
        panel.host.handle(.notice("Nothing changed on screen, so I stopped."))
        await panel.host.sync()
        #expect(panel.host.notice == nil)
        #expect(panel.host.takenOver == ActionRunner.pausedByYou)
    }
}
