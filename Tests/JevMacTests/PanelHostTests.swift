import Testing
import Synchronization
@testable import JevCore
@testable import JevMac

/// Phase 3's loop, faked: it records what it was handed.
final class RecordingReplanner: Replanning {
    let got = Mutex<[String]>([])
    let continued = Mutex(0)
    func replan(_ instruction: String) async { got.withLock { $0.append(instruction) } }
    func continueTask() async { continued.withLock { $0 += 1 } }
    var instructions: [String] { got.withLock { $0 } }
    var continues: Int { continued.withLock { $0 } }
}

/// A loop that decides slowly: the user types in Notes while it thinks, then it hands over its step.
final class DecidingLoop: Replanning {
    let runner = Mutex<ActionRunner?>(nil)
    let result = Mutex<ExecutionOutcome?>(nil)
    func replan(_ instruction: String) async {
        guard let r = runner.withLock({ $0 }) else { return }
        let mark = await r.mark
        await r.observe(InputObservation(.keyDown, key: .character("x"), targetPid: 1))
        let bold = Candidate(id: "c1", snapshotId: "s1", action: .clickElement(elementId: "e02"), targetElementId: "e02",
                             expectedPostcondition: "Bold pressed", label: "Bold")
        let out = await GatedExecutor(runner: r).execute(bold, observation: PanelHostTests.notes, riskHigh: false, since: mark)
        result.withLock { $0 = out }
    }
    func continueTask() async {}
}

@MainActor
struct PanelHostTests {
    static let bold = Element(id: "e02", role: "button", text: "Bold", where: "top", editable: false, secure: false,
                              frame: Frame(x: 100, y: 100, width: 40, height: 20))
    static let notes = Observation(snapshotId: "s1", takenAt: 0, app: AppIdentity(name: "Notes", bundleId: "com.apple.Notes", pid: 1),
                                   focusedField: nil, elements: [bold], truncated: false, tookMs: 0)

    /// A host over a real runner with the recording (fake) event sink. Nothing is posted anywhere.
    static func host(_ sink: RecordingEventSink = RecordingEventSink(), replanner: RecordingReplanner = RecordingReplanner()) -> PanelHost {
        PanelHost(replanner: replanner) { events in
            ActionRunner(sink: sink, perception: StillScreen(notes), onEvent: events, sleep: { _ in })
        }
    }

    @Test func aTakeoverShowsPausedAndOnlyResumeBringsItBack() async {
        let replanner = RecordingReplanner()
        let host = Self.host(replanner: replanner)
        host.handle(.agentCursor(AgentCursorState(.acting, label: "Click Bold")))
        #expect(host.activity == .acting(step: "Click Bold"))
        await host.runner.takeOver()
        await host.sync()
        #expect(host.runState == .paused)
        #expect(host.activity == .paused(step: "Click Bold", reason: ActionRunner.pausedByYou))
        #expect(host.takenOver == ActionRunner.pausedByYou)
        #expect(await host.runner.enqueue([.init(.click(elementId: "e02"))]) == false, "steps are refused while paused")

        host.resume()
        await host.pending?.value
        #expect(host.runState == .ready)
        #expect(host.activity == .ready)
        #expect(host.takenOver == nil)
        #expect(replanner.continues == 1, "the loop plans again from a fresh observation")
        #expect(await host.runner.enqueue([.init(.click(elementId: "e02"))]))
    }

    @Test func theScopeOutlineAndTheLastFailureAreKept() async {
        let host = Self.host()
        host.handle(.taskScope(app: "Notes", visibility: .covered))
        #expect(host.taskApp == "Notes")
        #expect(host.visibility == .covered)
        let sentence = "I can't click Export while Notes is behind another window. Bring Notes to the front, then ask again."
        let failed = ExecutionOutcome(result: ActionResult(dispatchId: "d1", status: .failed, detail: sentence, tookMs: 0),
                                      verification: Verification(dispatchId: "d1", expected: "", observed: "", outcome: .unknown,
                                                                 evidence: .none, nextStep: "observe"))
        let entry = LedgerEntry(dispatchId: "d1", utteranceId: "u1", revision: 0, snapshotId: "s1", candidateId: "c1",
                                dispatchedAt: 0, status: .failed)
        host.handle(.executed(entry, failed))
        #expect(host.notice == sentence)
        #expect(host.activity == .ready)
        host.handle(.agentCursor(AgentCursorState(.acting, label: "Click Bold")))
        #expect(host.notice == nil, "a new step clears it")
        #expect(host.cursor == AgentCursorState(.acting, label: "Click Bold"))
    }

    @Test func theAppSwitchNoticeIsThePausedReason() async {
        let host = Self.host()
        let notice = "You switched to Mail, so SpaceWalk stopped working in Notes."
        await host.runner.takeOver(reason: notice)
        await host.sync()
        #expect(host.activity == .paused(step: "", reason: notice))
        #expect(host.takenOver == notice)
    }

    @Test func stopStopsTheRunnerAndShowsStopped() async {
        let sink = RecordingEventSink()
        let host = Self.host(sink)
        host.stopAll()
        await host.pending?.value
        #expect(host.runState == .stopped)
        #expect(host.activity == .stopped(count: 0))
        #expect(await host.runner.enqueue([.init(.click(elementId: "e02"))]) == false)
        #expect(await sink.events.isEmpty)
    }

    @Test func theKillSwitchSeenByTheRunnerShowsStopped() async {
        let host = Self.host()
        await host.runner.observe(InputObservation(.keyDown, key: .character("."), modifiers: [.control, .option, .command]))
        await host.sync()
        #expect(host.runState == .stopped)
        #expect(host.activity == .stopped(count: 0))
    }

    @Test func aFreshInstructionResumesStartsANewTaskAndGoesToReplan() async {
        let replanner = RecordingReplanner()
        let host = Self.host(replanner: replanner)
        await host.runner.takeOver()
        await host.sync()
        host.submit("  make the title bold ")
        await host.pending?.value
        #expect(replanner.instructions == ["make the title bold"])
        #expect(host.runState == .ready)
        #expect(host.activity == .ready)
        #expect(await host.runner.enqueue([.init(.click(elementId: "e02"))]))
    }

    @Test func aFreshInstructionAfterStopAlsoStartsOver() async {
        let replanner = RecordingReplanner()
        let host = Self.host(replanner: replanner)
        host.stopAll()
        await host.pending?.value
        host.submit("open Notes")
        await host.pending?.value
        #expect(replanner.instructions == ["open Notes"])
        #expect(host.runState == .ready)
    }

    @Test func anEmptyDraftDoesNothing() async {
        let replanner = RecordingReplanner()
        let host = Self.host(replanner: replanner)
        await host.runner.takeOver()
        host.submit("   ")
        #expect(host.pending == nil)
        #expect(await host.runner.state == .paused, "only Resume or a real instruction resumes")
        #expect(replanner.instructions.isEmpty)
    }

    static func failed(_ detail: String) -> SessionEvent {
        let o = ExecutionOutcome(result: ActionResult(dispatchId: "d2", status: .failed, detail: detail, tookMs: 0),
                                 verification: Verification(dispatchId: "d2", expected: "", observed: "", outcome: .unknown,
                                                            evidence: .none, nextStep: "observe"))
        return .executed(LedgerEntry(dispatchId: "d2", utteranceId: "u1", revision: 0, snapshotId: "s1", candidateId: "c1",
                                     dispatchedAt: 0, status: .failed), o)
    }

    @Test func aCutOffStepIsNoNoticeWhilePausedOrStopped() async {
        // Pam: Paused must not say it twice, and Stopped must not say "You took over".
        let host = Self.host()
        await host.runner.takeOver()
        host.handle(Self.failed(ActionRunner.tookOverBefore))
        await host.sync()
        #expect(host.notice == nil)
        #expect(host.activity == .paused(step: "", reason: "You took over."))

        host.stopAll()
        await host.pending?.value
        host.handle(Self.failed(ActionRunner.stoppedBefore))
        #expect(host.notice == nil)
        #expect(host.activity == .stopped(count: 0))
    }

    @Test func aStepCutOffPartwayKeepsTheHalfDoneWarningAsThePausedReason() async {
        let host = Self.host()
        await host.runner.takeOver()
        host.handle(Self.failed(ActionRunner.tookOverDuring))
        await host.sync()
        #expect(host.activity == .paused(step: "", reason: ActionRunner.tookOverDuring))
        #expect(host.notice == nil)
    }

    @Test func placementAndScopeAreKept() {
        let host = Self.host()
        host.dock(.right)
        host.drag(horizontalOffset: 40)
        host.setScope(.screen)
        #expect(host.dock == .right)
        #expect(host.dragOffset == 40)
        #expect(host.scope == .screen)
    }

    /// Item 3 of the wiring card: the Drive-off offer shows as Showing, and goes when the cursor
    /// does (the user clicked the target, or the next step starts).
    @Test func theLookHereCursorShowsAsShowingUntilItGoes() async {
        let host = Self.host()
        let p = ScreenPoint(x: 120, y: 110)
        host.handle(.agentCursor(AgentCursorState(.showing, at: p, label: "Click Export")))
        #expect(host.activity == .showing(target: "Click Export"))
        host.handle(.agentCursor(AgentCursorState(.idle, at: p)))
        #expect(host.activity == .ready)
        host.handle(.agentCursor(AgentCursorState(.showing, at: p, label: "Click Export")))
        host.handle(.agentCursor(AgentCursorState(.acting, label: "Click Bold")))
        #expect(host.activity == .acting(step: "Click Bold"))
    }

    @Test func showingIsNotShownWhilePaused() async {
        let host = Self.host()
        await host.runner.takeOver()
        await host.sync()
        host.handle(.agentCursor(AgentCursorState(.showing, at: ScreenPoint(x: 1, y: 1), label: "Click Export")))
        await host.sync()
        #expect(host.activity == .paused(step: "Click Export", reason: ActionRunner.pausedByYou))
    }

    /// God's item 2: the panel gets the task app's visibility. Only a task app known to be in
    /// front draws the outline.
    @Test func windowVisibilityFollowsTheTaskScope() async {
        let host = Self.host()
        #expect(host.windowVisibility == .frontmost, "no task yet")
        host.handle(.taskScope(app: "Notes", visibility: .front))
        #expect(host.windowVisibility == .frontmost)
        host.handle(.taskScope(app: "Notes", visibility: .covered))
        #expect(host.windowVisibility == .covered(app: "Notes"))
        host.handle(.taskScope(app: "Notes", visibility: .unknown))
        #expect(host.windowVisibility == .covered(app: "Notes"))
        #expect(!host.windowVisibility.allowsOutline)
    }

    /// Issue #57: input while the loop decides is a takeover; the step it decided is refused and
    /// the panel shows the takeover, not the refusal.
    @Test func inputWhileTheLoopDecidesRefusesTheDecidedStep() async {
        let sink = RecordingEventSink()
        let loop = DecidingLoop()
        let host = PanelHost(replanner: loop) { events in
            ActionRunner(sink: sink, perception: StillScreen(Self.notes), onEvent: events, sleep: { _ in })
        }
        loop.runner.withLock { $0 = host.runner }
        host.submit("make it bold")
        await host.pending?.value
        await host.sync()
        let out = loop.result.withLock { $0 }
        #expect(out?.result.status == .failed)
        #expect(out?.result.detail == ActionRunner.isPaused)
        #expect(await sink.events.isEmpty)
        #expect(host.runState == .paused)
        #expect(host.takenOver == ActionRunner.pausedByYou)
        #expect(host.notice == nil)
    }

    /// Issue #69: while a voice command acts, a typed request is refused: nothing is resumed or
    /// planned, and the panel says why. Once voice is done, the request runs and gives the lock back.
    @Test func aRequestWaitsForNoVoiceCommand() async {
        let lock = ActingLock()
        let replanner = RecordingReplanner()
        let host = PanelHost(replanner: replanner, lock: lock) { events in
            ActionRunner(sink: RecordingEventSink(), perception: StillScreen(Self.notes), onEvent: events, sleep: { _ in })
        }
        await host.runner.takeOver()
        #expect(lock.acquire(.voice))
        host.submit("make it bold")
        await host.pending?.value
        #expect(host.notice == ActingLock.refusal(.panel))
        #expect(replanner.instructions.isEmpty)
        #expect(await host.runner.state == .paused, "a refused request resumes nothing")

        lock.release(.voice)
        host.submit("make it bold")
        await host.pending?.value
        #expect(replanner.instructions == ["make it bold"])
        #expect(lock.holder == nil, "the request gave the lock back")
    }

    /// Issue #69: the voice side's pause pauses the panel's task, saying why; its kill phrase stops it.
    @Test func voicesPauseAndStopReachTheRunner() async {
        let lock = ActingLock()
        let host = PanelHost(replanner: RecordingReplanner(), lock: lock) { events in
            ActionRunner(sink: RecordingEventSink(), perception: StillScreen(Self.notes), onEvent: events, sleep: { _ in })
        }
        await lock.stopOthers(than: .voice, .paused)
        await host.sync()
        #expect(host.runState == .paused)
        await host.runner.resume()
        await lock.stopOthers(than: .voice, .killPhrase)
        await host.sync()
        #expect(host.runState == .stopped)
    }

    /// #75 review: the corner while voice is paused stops the panel mid-step, with the lock free.
    @Test func theCornerStopsAPanelStepWhileVoiceIsPaused() async {
        let lock = ActingLock()
        let host = PanelHost(replanner: RecordingReplanner(), lock: lock) { events in
            ActionRunner(sink: RecordingEventSink(), perception: StillScreen(Self.notes), onEvent: events, sleep: { _ in })
        }
        await host.runner.enqueue([.init(.click(elementId: "e02"))])
        #expect(lock.holder == nil)
        await host.stopIfActing()
        await host.sync()
        #expect(host.runState == .stopped)
    }
}
