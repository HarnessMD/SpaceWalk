import Foundation
import Testing
@testable import JevCore

/// A confirmer that answers as scripted and can run something while the "card" is open.
actor ScriptedConfirmer: Confirmer {
    var answer: ConfirmationAnswer
    var asked: [ConfirmationRequest] = []
    private var whileOpen: (@Sendable () async -> Void)?
    init(_ answer: ConfirmationAnswer) { self.answer = answer }
    func setWhileOpen(_ f: @escaping @Sendable () async -> Void) { whileOpen = f }
    func confirm(_ request: ConfirmationRequest) async -> ConfirmationAnswer {
        asked.append(request)
        if let whileOpen { await whileOpen() }
        return answer
    }
}

/// The element-list seam, faked: one observation, and optionally another from the second `invalidate()` on:
/// the runner's first is before the gate, its second after a Yes.
actor ScreenFake: Perceiving {
    private var current: Observation
    private let afterInvalidate: Observation?
    private var invalidated = false
    init(_ o: Observation, afterInvalidate: Observation? = nil) { current = o; self.afterInvalidate = afterInvalidate }
    func observe() async -> Observation { current }
    func invalidate() async {
        if invalidated, let afterInvalidate { current = afterInvalidate }
        invalidated = true
    }
}

/// The element-list seam, faked as a sequence: each observe() returns the next screen, the
/// last one repeating. For "the user clicked into another app between steps".
actor ScreenSequence: Perceiving {
    private var screens: [Observation]
    init(_ s: [Observation]) { screens = s }
    func observe() async -> Observation { screens.count > 1 ? screens.removeFirst() : screens[0] }
    func invalidate() async {}
}

/// The executor seam, faked, for delegated candidates.
actor FakeInner: Executing {
    var ran: [Candidate] = []
    func execute(_ candidate: Candidate, observation: Observation) async -> ExecutionOutcome {
        ran.append(candidate)
        return ExecutionOutcome(result: ActionResult(dispatchId: "", status: .acknowledged, detail: "inner", tookMs: 0),
                                verification: Verification(dispatchId: "", expected: "", observed: "", outcome: .verified, evidence: .none, nextStep: ""))
    }
}

/// Every `SessionEvent` the runner sends: the UI seam.
final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [SessionEvent] = []
    func add(_ e: SessionEvent) { lock.withLock { items.append(e) } }
    var all: [SessionEvent] { lock.withLock { items } }
    var cursor: [AgentCursorState] { all.compactMap { if case .agentCursor(let s) = $0 { return s }; return nil } }
    var borrows: [PointerBorrow?] { all.compactMap { if case .pointerBorrow(let b) = $0 { return .some(b) }; return nil } }
}

final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var t = 100.0
    func now() -> Double { lock.withLock { t } }
    func advance(_ s: Double) { lock.withLock { t += s } }
}

actor Waits { var ms: [Int] = []; func add(_ n: Int) { ms.append(n) } }
actor Holder { var runner: ActionRunner?; func set(_ r: ActionRunner) { runner = r } }

/// The front app and the task's app apart (#63): `observe(app:)` reads the asked app behind
/// another, or reports it unavailable when it can't.
actor TwoApps: Perceiving {
    private var front: Observation
    private let behind: [Int32: Observation]
    init(front: Observation, behind: [Observation] = []) {
        self.front = front
        self.behind = Dictionary(behind.map { ($0.app.pid, $0) }, uniquingKeysWith: { a, _ in a })
    }
    func setFront(_ o: Observation) { front = o }
    func observe() async -> Observation { front }
    func observe(app: AppIdentity?) async -> Observation {
        guard let app, app.pid != front.app.pid else { return front }
        return behind[app.pid] ?? .unavailable(app)
    }
    func invalidate() async {}
}

struct ActionRunnerTests {
    static func el(_ id: String, _ text: String, role: String = "button", x: Double = 100) -> Element {
        Element(id: id, role: role, text: text, where: "center", editable: false, secure: false,
                frame: Frame(x: x, y: 100, width: 80, height: 20))
    }
    static func screen(_ els: [Element], app: AppIdentity = notes, focused: FocusedField? = FocusedField(role: "textarea", label: "Body")) -> Observation {
        Observation(snapshotId: "s1", takenAt: 0, app: app, focusedField: focused, elements: els, truncated: false, tookMs: 0)
    }
    static let notes = AppIdentity(name: "Notes", bundleId: "com.apple.Notes", pid: 1)
    static let finder = AppIdentity(name: "Finder", bundleId: "com.apple.finder", pid: 2)
    static let notesScreen = screen([el("e01", "Body", role: "textarea", x: 0), el("e02", "Bold"), el("e03", "Delete")])

    static func runner(_ sink: RecordingEventSink, confirmer: any Confirmer = DenyingConfirmer(), events: EventLog = EventLog(),
                       perception: any Perceiving = ScreenFake(notesScreen), inner: (any Executing)? = nil,
                       pointer: Bool = true, clock: TestClock = TestClock(), timing: ActionRunner.Timing = .init(),
                       sleep: @escaping @Sendable (Int) async -> Void = { _ in }) -> ActionRunner {
        ActionRunner(sink: sink, perception: perception, confirmer: confirmer, inner: inner, allowPointer: pointer,
                     timing: timing, onEvent: { events.add($0) }, now: { clock.now() }, sleep: sleep)
    }
    /// A click in the target app (Notes, pid 1): a takeover in every mode.
    static let userClick = InputObservation(.mouseDown, targetPid: 1)
    static let esc = InputObservation(.keyDown, key: .named(.escape))
    static let bold = ScreenPoint(x: 140, y: 110)

    // MARK: B2. Takeover after the safety decision; takeover cancels every queued action.

    @Test func takeoverWhileTheCardIsOpenCancelsEvenAfterYes() async {
        let sink = RecordingEventSink()
        let confirmer = ScriptedConfirmer(.yes)
        let r = Self.runner(sink, confirmer: confirmer)
        await confirmer.setWhileOpen { await r.observe(Self.userClick) }
        await r.enqueue([.init(.click(elementId: "e03")), .init(.key(.named(.tab)))])
        let results = await r.run()
        #expect(results.map(\.1) == [.cancelled(ActionRunner.tookOverBefore)])
        #expect(await sink.events.isEmpty)
        #expect(await r.queue.isEmpty)
        #expect(await r.state == .paused)
    }

    // MARK: Issue #57. Takeover counts while the loop is deciding (nothing queued yet).

    @Test func aKeyInTheTaskAppWhileTheLoopDecidesIsATakeover() async {
        let sink = RecordingEventSink()
        let events = EventLog()
        let r = Self.runner(sink, events: events, pointer: false)
        await r.taskStarted()
        let mark = await r.mark
        await r.observe(InputObservation(.keyDown, key: .character("x"), targetPid: 1))
        #expect(await r.state == .paused)
        #expect(events.all.contains(.cancelled(reason: ActionRunner.pausedByYou)))
        #expect(await r.enqueue([.init(.click(elementId: "e02"))], since: mark) == false)
        await r.resume()
        #expect(await r.enqueue([.init(.click(elementId: "e02"))], since: mark) == false, "decided before the takeover: refused even after Resume")
        #expect(await r.refusal == ActionRunner.tookOverBefore)
        #expect(await sink.events.isEmpty)
    }

    @Test func backgroundModeWhileDecidingIgnoresMovesAndOtherApps() async {
        let r = Self.runner(RecordingEventSink(), pointer: false)
        await r.taskStarted()
        await r.observe(InputObservation(.mouseMove, targetPid: 1))
        await r.observe(InputObservation(.mouseDown, targetPid: 2))
        await r.observe(InputObservation(.keyDown, key: .character("x"), targetPid: 2))
        #expect(await r.state == .ready)
        await r.observe(InputObservation(.scroll, targetPid: 1))
        #expect(await r.state == .paused, "a scroll aimed at the task app counts")
    }

    @Test func anUnknownTargetWhileDecidingCounts() async {
        let r = Self.runner(RecordingEventSink(), pointer: false)
        await r.taskStarted()
        await r.observe(InputObservation(.mouseDown))
        #expect(await r.state == .paused)
    }

    @Test func driveModeWhileDecidingCountsAnyInput() async {
        let r = Self.runner(RecordingEventSink(), pointer: true)
        await r.taskStarted()
        await r.observe(InputObservation(.mouseMove, targetPid: 2))
        #expect(await r.state == .paused)
    }

    // MARK: God's --panel card, item 4. Input to SpaceWalk's own panel is not a takeover.

    static func driveRunner(own: Int32) -> ActionRunner {
        ActionRunner(sink: RecordingEventSink(), perception: ScreenFake(notesScreen), allowPointer: true, ownPid: own, sleep: { _ in })
    }

    @Test func driveModeIgnoresClicksAndKeysOnOurOwnPanel() async {
        let r = Self.driveRunner(own: 99)
        await r.taskStarted()
        await r.observe(InputObservation(.mouseDown, targetPid: 99, location: ScreenPoint(x: 5, y: 5)))
        await r.observe(InputObservation(.mouseUp, targetPid: 99))
        await r.observe(InputObservation(.keyDown, key: .character("b"), targetPid: 99))
        await r.observe(InputObservation(.scroll, targetPid: 99))
        #expect(await r.state == .ready, "typing the next instruction or pressing a panel button")
        await r.observe(InputObservation(.mouseDown, targetPid: 2))
        #expect(await r.state == .paused, "a click anywhere else still is a takeover")
    }

    @Test func escTwiceOnOurPanelStillStops() async {
        let r = Self.driveRunner(own: 99)
        await r.taskStarted()
        await r.observe(InputObservation(.keyDown, key: .named(.escape), targetPid: 99))
        await r.observe(InputObservation(.keyDown, key: .named(.escape), targetPid: 99))
        #expect(await r.state == .stopped)
    }

    @Test func anUnknownTargetStillCountsWithOurPidSet() async {
        let r = Self.driveRunner(own: 99)
        await r.taskStarted()
        await r.observe(InputObservation(.mouseDown))
        #expect(await r.state == .paused)
    }

    @Test func afterTheRequestEndsIdleInputIsNotATakeover() async {
        let r = Self.runner(RecordingEventSink(), pointer: true)
        await r.taskStarted()
        await r.taskEnded()
        await r.observe(Self.userClick)
        #expect(await r.state == .ready)
    }

    @Test func aStepDecidedBeforeAStopSaysYouStoppedIt() async {
        let r = Self.runner(RecordingEventSink())
        let mark = await r.mark
        await r.stop()
        await r.resume()
        #expect(await r.enqueue([.init(.click(elementId: "e02"))], since: mark) == false)
        #expect(await r.refusal == ActionRunner.stoppedBefore)
    }

    // MARK: The task's app behind another (Jim, #63): Background mode keeps working in it.

    static let keyA: ActionRunner.Step = .init(.key(.char("a")))
    static let keyB: ActionRunner.Step = .init(.key(.char("b")))

    @Test func aBackgroundStepActsInTheTaskAppBehindAnother() async {
        let sink = RecordingEventSink()
        let events = EventLog()
        let screens = TwoApps(front: Self.notesScreen, behind: [Self.notesScreen])
        let r = Self.runner(sink, events: events, perception: screens, pointer: false)
        await r.enqueue([Self.keyA])
        #expect(await r.run().map(\.1) == [.done])
        await screens.setFront(Self.mailScreen)   // the user works in Mail; the task stays in Notes
        await r.enqueue([Self.keyB])
        #expect(await r.run().map(\.1) == [.done])
        #expect(await r.state == .ready)
        #expect(await r.taskApp == Self.notes)
        #expect(await sink.events.count == 4, "both keys went to Notes")
        #expect(!events.all.contains { if case .cancelled = $0 { return true }; return false })
    }

    @Test func aTaskAppThatCannotBeReadRefusesTheStep() async {
        let sink = RecordingEventSink()
        let screens = TwoApps(front: Self.notesScreen)
        let r = Self.runner(sink, perception: screens, pointer: false)
        await r.enqueue([Self.keyA])
        _ = await r.run()
        await screens.setFront(Self.mailScreen)
        await r.enqueue([Self.keyB])
        #expect(await r.run().map(\.1) == [.refused("I can't read Notes right now, so nothing was done.")])
        #expect(await sink.events.count == 2, "nothing was sent to Mail")
        #expect(await r.state == .ready)
    }

    @Test func driveModeStillStopsWhenTheUserSwitchesApps() async {
        let screens = TwoApps(front: Self.notesScreen, behind: [Self.notesScreen])
        let r = Self.runner(RecordingEventSink(), perception: screens, pointer: true)
        await r.enqueue([Self.keyA])
        _ = await r.run()
        await screens.setFront(Self.mailScreen)
        await r.enqueue([Self.keyB])
        #expect(await r.run().map(\.1) == [.cancelled("You switched to Mail, so SpaceWalk stopped working in Notes.")])
    }

    @Test func theTaskAppIsNilBeforeThePinAndWhileARepinWaits() async {
        let screens = TwoApps(front: Self.notesScreen)
        let r = Self.runner(RecordingEventSink(), perception: screens, inner: FakeInner(), pointer: false)
        #expect(await r.taskApp == nil)
        let open = Candidate(id: "c10", snapshotId: "s1", action: .openApp(bundleId: "com.apple.mail", name: "Mail"), expectedPostcondition: "")
        await r.enqueue([.init(.delegate(open))])
        _ = await r.run()
        #expect(await r.pinnedApp == Self.notes)
        #expect(await r.taskApp == nil, "the loop reads the front app until Mail is pinned")
        await screens.setFront(Self.mailScreen)
        await r.enqueue([Self.keyA])
        _ = await r.run()
        #expect(await r.taskApp == Self.mail)
    }

    /// The user clicks over to Mail while the first step is being decided for Notes. A key has no
    /// element to check, so only the app tells the runner that this is the wrong place.
    @Test func aFirstStepDecidedInAnotherAppNeverRunsInTheFrontOne() async {
        let step = ActionRunner.Step(.key(.named(.return)), app: Self.notes)
        let sink = RecordingEventSink()
        let r = Self.runner(sink, perception: TwoApps(front: Self.mailScreen, behind: [Self.notesScreen]), pointer: false)
        await r.enqueue([step])
        #expect(await r.run().map(\.1) == [.done])
        #expect(await r.taskApp == Self.notes, "it runs in Notes, behind Mail")

        let unseen = RecordingEventSink()
        let cannotSee = Self.runner(unseen, perception: TwoApps(front: Self.mailScreen), pointer: false)
        await cannotSee.enqueue([step])
        #expect(await cannotSee.run().map(\.1) == [.refused("I can't read Notes right now, so nothing was done.")])
        #expect(await unseen.events.isEmpty)

        let drive = RecordingEventSink()
        let driving = Self.runner(drive, perception: TwoApps(front: Self.mailScreen, behind: [Self.notesScreen]), pointer: true)
        await driving.enqueue([step])
        #expect(await driving.run().map(\.1) == [.cancelled("You switched to Mail, so SpaceWalk stopped working in Notes.")])
        #expect(await drive.events.isEmpty)
    }

    @Test func aStepDecidedBeforeTheOpenedAppCameForwardIsRefused() async {
        let sink = RecordingEventSink(), screens = TwoApps(front: Self.notesScreen, behind: [Self.notesScreen])
        let r = Self.runner(sink, perception: screens, inner: FakeInner(), pointer: false)
        let open = Candidate(id: "c10", snapshotId: "s1", action: .openApp(bundleId: "com.apple.mail", name: "Mail"), expectedPostcondition: "")
        await r.enqueue([.init(.delegate(open), app: Self.notes)])
        _ = await r.run()
        await screens.setFront(Self.mailScreen)
        await r.enqueue([ActionRunner.Step(.key(.named(.return)), app: Self.notes)])
        guard case .refused = await r.run().first?.1 else { Issue.record("a step for Notes ran in Mail"); return }
        #expect(await sink.events.isEmpty)
        #expect(await r.taskApp == Self.mail, "the next look is at Mail")
    }

    @Test func aMenuCommandThatBringsTheTaskAppForwardIsOurOwn() async {
        let holder = Holder()
        actor MenuPresser: Executing {
            let holder: Holder
            init(_ h: Holder) { holder = h }
            func execute(_ candidate: Candidate, observation: Observation) async -> ExecutionOutcome {
                // Pressing a background app's menu item may bring it to the front.
                await holder.runner?.observe(InputObservation(.appActivated, targetPid: 1))
                return await FakeInner().execute(candidate, observation: observation)
            }
        }
        let screens = TwoApps(front: Self.notesScreen, behind: [Self.notesScreen])
        let r = Self.runner(RecordingEventSink(), perception: screens, inner: MenuPresser(holder), pointer: false)
        await holder.set(r)
        await r.enqueue([Self.keyA])
        _ = await r.run()
        await screens.setFront(Self.mailScreen)
        let menu = Candidate(id: "c11", snapshotId: "s1", action: .menuItem(id: "m1", path: "Format > Bold"), expectedPostcondition: "")
        await r.enqueue([.init(.delegate(menu))])
        #expect(await r.run().count == 1)
        await r.observe(InputObservation(.appActivated, targetPid: 1))   // within the grace after it
        #expect(await r.state == .ready)
    }

    @Test func aStepCutOffByStopSaysYouStoppedSpaceWalk() async {
        // Pam: after Stop the panel must not say "You took over".
        let sink = RecordingEventSink()
        let confirmer = ScriptedConfirmer(.yes)
        let r = Self.runner(sink, confirmer: confirmer)
        await confirmer.setWhileOpen { await r.stop() }
        await r.enqueue([.init(.click(elementId: "e03"))])
        #expect(await r.run().map(\.1) == [.cancelled(ActionRunner.stoppedBefore)])
        #expect(await sink.events.isEmpty)
    }

    @Test func longTypingCutOffByStopSaysSoToo() async {
        let sink = RecordingEventSink()
        let r = Self.runner(sink)
        await sink.onBeforePost { _ in await r.stop() }
        await r.enqueue([.init(.type(text: String(repeating: "a", count: 45), elementId: nil))])
        #expect(await r.run().map(\.1) == [.cancelled(ActionRunner.stoppedDuring)])
    }

    @Test func takeoverMidQueueCancelsEveryQueuedAction() async {
        let sink = RecordingEventSink()
        let events = EventLog()
        let r = Self.runner(sink, events: events)
        await sink.onBeforePost { e in if case .keyDown(.character("b"), _) = e { await r.observe(Self.userClick) } }
        await r.enqueue([.init(.key(.char("a"))), .init(.key(.char("b"))), .init(.key(.char("c"))), .init(.key(.char("d")))])
        let results = await r.run()
        #expect(results.map(\.1) == [.done, .done])
        // The "b" press was already under way: its key up still follows, so nothing is left held.
        #expect(await sink.events == [.keyDown(.character("a"), modifiers: []), .keyUp(.character("a"), modifiers: []),
                                      .keyDown(.character("b"), modifiers: []), .keyUp(.character("b"), modifiers: [])])
        #expect(await r.notes.contains(.tookOver(dropped: 2)))
        #expect(events.all.contains(.cancelled(reason: ActionRunner.pausedByYou)))
        #expect(await r.state == .paused)
    }

    @Test func takeoverStopsLongTypingBetweenChunks() async {
        let sink = RecordingEventSink()
        let r = Self.runner(sink)
        await sink.onBeforePost { _ in await r.observe(InputObservation(.keyDown, key: .character("x"))) }
        await r.enqueue([.init(.type(text: String(repeating: "a", count: 45), elementId: nil))])
        let results = await r.run()
        #expect(results.map(\.1) == [.cancelled(ActionRunner.tookOverDuring)])
        #expect(await sink.events.count == 1)
    }

    @Test func neverResumesByItself() async {
        let r = Self.runner(RecordingEventSink())
        await r.enqueue([.init(.key(.named(.tab)))])
        await r.observe(Self.userClick)
        #expect(await r.run().isEmpty)
        #expect(await r.enqueue([.init(.key(.named(.tab)))]) == false, "steps decided before the takeover are stale")
        await r.observe(InputObservation(.mouseUp))
        #expect(await r.state == .paused)
        await r.resume()
        #expect(await r.state == .ready)
        #expect(await r.queue.isEmpty, "Resume does not bring cancelled steps back")
        #expect(await r.enqueue([.init(.key(.named(.tab)))]))
        #expect(await r.run().map(\.1) == [.done])
    }

    @Test func ourOwnEventsAreNotATakeover() async {
        let sink = RecordingEventSink()
        let r = Self.runner(sink)
        await sink.onBeforePost { _ in await r.observe(InputObservation(.mouseMove, isOurs: true)) }
        await r.enqueue([.init(.click(elementId: "e02")), .init(.key(.named(.tab)))])
        #expect(await r.run().map(\.1) == [.done, .done])
        #expect(await r.state == .ready)
    }

    // MARK: the takeover rule (god, 2026-12-16): background mode counts only the target app

    static func queued() async -> ActionRunner {
        let r = Self.runner(RecordingEventSink())
        await r.enqueue([.init(.click(elementId: "e02")), .init(.key(.named(.tab)))])
        _ = await r.run()          // learns the target app, Notes (pid 1)
        await r.enqueue([.init(.key(.named(.tab)))])
        return r
    }

    /// #75 review: the corner while voice is paused stops a step still queued after the request
    /// gave the lock back, and leaves an idle runner alone (no stop notice).
    @Test func theCornerStopsAQueuedStepEvenWithTheLockFree() async {
        let r = await Self.queued()
        await r.stopIfActing(requestOpen: false)
        #expect(await r.state == .stopped)
        #expect(await r.queue.isEmpty)
    }

    @Test func theCornerLeavesAnIdleRunnerAlone() async {
        let events = EventLog()
        let r = Self.runner(RecordingEventSink(), events: events)
        await r.stopIfActing(requestOpen: false)
        #expect(await r.state == .ready)
        #expect(events.all.isEmpty)
        await r.taskStarted()
        await r.stopIfActing(requestOpen: false)
        #expect(await r.state == .stopped, "a request still being decided counts")
    }

    @Test func inBackgroundModeMouseMovesNeverCancel() async {
        let r = await Self.queued()
        await r.observe(InputObservation(.mouseMove, targetPid: 1))
        await r.observe(InputObservation(.mouseMove))
        #expect(await r.state == .ready)
        #expect(await r.queue.count == 1)
    }

    @Test func inBackgroundModeInputToAnotherAppDoesNotCancel() async {
        let r = await Self.queued()
        await r.observe(InputObservation(.mouseDown, targetPid: 99))
        await r.observe(InputObservation(.keyDown, key: .character("a"), targetPid: 99))
        await r.observe(InputObservation(.scroll, targetPid: 99))
        await r.observe(InputObservation(.appActivated, targetPid: 99))
        #expect(await r.state == .ready, "the user keeps working in Safari")
        #expect(await r.queue.count == 1, "the user keeps working in Safari")
    }

    @Test func inBackgroundModeInputToTheTargetAppCancels() async {
        for o in [InputObservation(.mouseDown, targetPid: 1), InputObservation(.keyDown, key: .character("a"), targetPid: 1),
                  InputObservation(.scroll, targetPid: 1), InputObservation(.flagsChanged, modifiers: .command, targetPid: 1)] {
            let r = await Self.queued()
            await r.observe(o)
            #expect(await r.state == .paused, "\(o.kind)")
            #expect(await r.queue.isEmpty, "\(o.kind)")
        }
    }

    @Test func anUnknownTargetCancels() async {
        let r = await Self.queued()
        await r.observe(InputObservation(.mouseDown))
        #expect(await r.state == .paused)
    }

    @Test func theUserBringingTheTargetAppToTheFrontCancels() async {
        // Cmd-Tab or a Dock click into Notes: the user's next keys would go there.
        let r = await Self.queued()
        await r.observe(InputObservation(.appActivated, targetPid: 1))
        #expect(await r.state == .paused)
        #expect(await r.queue.isEmpty)
    }

    @Test func anAppTheAgentOpenedItselfIsNotATakeover() async {
        let clock = TestClock()
        let holder = Holder()
        actor Opener: Executing {
            let holder: Holder
            init(_ h: Holder) { holder = h }
            func execute(_ candidate: Candidate, observation: Observation) async -> ExecutionOutcome {
                await holder.runner?.observe(InputObservation(.appActivated, targetPid: 1))
                return await FakeInner().execute(candidate, observation: observation)
            }
        }
        let r = Self.runner(RecordingEventSink(), inner: Opener(holder), clock: clock)
        await holder.set(r)
        let open = Candidate(id: "c5", snapshotId: "s1", action: .openApp(bundleId: "com.apple.Notes", name: "Notes"), expectedPostcondition: "")
        await r.enqueue([.init(.delegate(open)), .init(.key(.named(.tab)))])
        #expect(await r.run().count == 2)
        await r.enqueue([.init(.key(.named(.tab)))])
        await r.observe(InputObservation(.appActivated, targetPid: 1))
        #expect(await r.state == .ready, "the late activation notice is still ours")
        clock.advance(ActionRunner.ownActivationGrace + 0.1)
        await r.observe(InputObservation(.appActivated, targetPid: 1))
        #expect(await r.state == .paused)
    }

    @Test func whileThePointerIsBorrowedAnyInputCancels() {
        #expect(InputObservation(.mouseMove).cancels(targetApp: 1, pointerBorrowed: true))
        #expect(InputObservation(.mouseDown, targetPid: 99).cancels(targetApp: 1, pointerBorrowed: true))
        #expect(!InputObservation(.mouseMove).cancels(targetApp: 1, pointerBorrowed: false))
        #expect(!InputObservation(.mouseMove, isOurs: true).cancels(targetApp: 1, pointerBorrowed: true))
    }

    @Test func escTwiceStopsWhateverAppItGoesTo() async {
        let r = await Self.queued()
        await r.observe(InputObservation(.keyDown, key: .named(.escape), targetPid: 99))
        await r.observe(InputObservation(.keyDown, key: .named(.escape), targetPid: 99))
        #expect(await r.state == .stopped)
    }

    @Test func theCardSaysWhichAppAndWhatKindButNoScreenText() async {
        // Kevin on #23: only the preview carries the element's screen text.
        let confirmer = ScriptedConfirmer(.no)
        let messages = ScreenFake(Self.screen([Self.el("e04", "Send to Alex")],
                                              app: AppIdentity(name: "Messages", bundleId: "com.apple.MobileSMS", pid: 3)))
        let r = Self.runner(RecordingEventSink(), confirmer: confirmer, perception: messages)
        await r.enqueue([.init(.click(elementId: "e04"))])
        _ = await r.run()
        let q = await confirmer.asked.first
        #expect(q?.app == "Messages" && q?.actionKind == .click && q?.category == .send)
        #expect(q?.preview == "Send to Alex")
        #expect(q?.reason.contains("Alex") == false && q?.reason.contains("Send to") == false)
        #expect(q?.origin == .screen(app: "Messages"))
    }

    // MARK: Pam's guard: the task's app is pinned

    static let mail = AppIdentity(name: "Mail", bundleId: "com.apple.mail", pid: 5)
    static let mailScreen = screen([el("e01", "Inbox", role: "row", x: 0), el("e02", "Archive"), el("e03", "Delete")], app: mail)

    @Test func aStepNeverActsInAnAppTheUserSwitchedTo() async {
        // A Dock click to Mail is not a takeover in background mode, but "e02" in Mail is not
        // the e02 that was decided in Notes.
        let sink = RecordingEventSink()
        let events = EventLog()
        let r = Self.runner(sink, events: events, perception: ScreenSequence([Self.notesScreen, Self.mailScreen]))
        await r.enqueue([.init(.click(elementId: "e02")), .init(.click(elementId: "e02")), .init(.key(.named(.tab)))])
        let results = await r.run()
        #expect(results.map(\.1) == [.done, .cancelled("You switched to Mail, so SpaceWalk stopped working in Notes.")])
        #expect(await sink.events == [.press(elementId: "e02", at: Self.bold)], "nothing in Mail")
        #expect(await r.state == .paused)
        #expect(await r.queue.isEmpty)
        #expect(events.all.contains { if case .cancelled(let why) = $0 { return why == "You switched to Mail, so SpaceWalk stopped working in Notes." }; return false })
    }

    @Test func thePinFollowsAnAppSpaceWalkOpenedItself() async {
        let sink = RecordingEventSink()
        let r = Self.runner(sink, perception: ScreenSequence([Self.notesScreen, Self.mailScreen]), inner: FakeInner())
        let open = Candidate(id: "c6", snapshotId: "s1", action: .openApp(bundleId: "com.apple.mail", name: "Mail"), expectedPostcondition: "")
        await r.enqueue([.init(.delegate(open)), .init(.click(elementId: "e02"))])
        #expect(await r.run().map(\.1).count == 2)
        #expect(await r.pinnedApp == Self.mail)
        #expect(await sink.events == [.press(elementId: "e02", at: Self.bold)])
    }

    @Test func theUserSwitchingAppsWhileSpaceWalkOpensOneIsStillATakeover() async {
        // Pam's race: "open Notes" is launching, the user clicks into Mail; the pin must not follow.
        let sink = RecordingEventSink()
        let r = Self.runner(sink, perception: ScreenSequence([Self.notesScreen, Self.mailScreen]), inner: FakeInner())
        let open = Candidate(id: "c7", snapshotId: "s1", action: .openApp(bundleId: "com.apple.Notes", name: "Notes"), expectedPostcondition: "")
        await r.enqueue([.init(.delegate(open)), .init(.type(text: "milk", elementId: nil))])
        let results = await r.run()
        #expect(results.last?.1 == .cancelled("You switched to Mail, so SpaceWalk stopped working in Notes."))
        #expect(await sink.events.isEmpty, "nothing typed in Mail")
    }

    @Test func menuCommandsKeepThePin() {
        #expect(ActionRunner.openedApp(by: .menuItem(id: "m1", path: "File › New")) == nil)
        #expect(ActionRunner.openedApp(by: .goBack) == nil)
        #expect(ActionRunner.openedApp(by: .openApp(bundleId: "com.apple.mail", name: "Mail"))?(Self.mail) == true)
        #expect(ActionRunner.openedApp(by: .openSite(url: "https://example.com", label: "Example"))?(Self.mail) == false)
    }

    @Test func refusalsUsePlainWords() {
        #expect(ActionRunner.screenChanged("Click Bold") == "The screen changed before I could click Bold, so nothing was clicked.")
        #expect(ActionRunner.screenChanged("Type in Search") == "The screen changed before I could type in Search, so nothing was typed.")
        #expect(ActionRunner.screenChanged(nil) == "The screen changed before I could do that, so nothing was done.")
    }

    @Test func aNewRequestPinsTheAppInFront() async {
        let r = Self.runner(RecordingEventSink(), perception: ScreenSequence([Self.notesScreen, Self.mailScreen]))
        await r.enqueue([.init(.key(.named(.tab)))])
        _ = await r.run()
        await r.beginTask()
        await r.enqueue([.init(.key(.named(.tab)))])
        #expect(await r.run().map(\.1) == [.done])
        #expect(await r.pinnedApp == Self.mail)
    }

    @Test func theFreshElementMustBeTheDecidedOne() async {
        // Decided on "Bold"; by the time it runs, e02 is "Delete" in the same app.
        let later = Self.screen([Self.el("e01", "Body", role: "textarea", x: 0), Self.el("e02", "Delete")])
        let sink = RecordingEventSink()
        let ex = GatedExecutorTests.exec(sink, perception: ScreenFake(later))
        let o = await ex.execute(GatedExecutorTests.cand(.clickElement(elementId: "e02"), target: "e02"), observation: Self.notesScreen)
        #expect(o.result.detail == "The screen changed before I could click Bold, so nothing was clicked.")
        #expect(await sink.events.isEmpty)
    }

    @Test func idleInputIsNotATakeover() async {
        let r = Self.runner(RecordingEventSink())
        await r.observe(Self.userClick)
        #expect(await r.state == .ready)
    }

    // MARK: kill switch

    @Test func escTwiceStops() async {
        let clock = TestClock()
        let events = EventLog()
        let r = Self.runner(RecordingEventSink(), events: events, clock: clock)
        await r.enqueue([.init(.key(.named(.tab)))])
        await r.observe(Self.esc)
        #expect(await r.state == .paused, "the first Esc is a takeover")
        clock.advance(0.3)
        await r.observe(Self.esc)
        #expect(await r.state == .stopped)
        #expect(events.cursor.last == .hidden)
        #expect(events.all.last == .cancelled(reason: ActionRunner.stoppedNotice))
        #expect(await r.enqueue([.init(.key(.named(.tab)))]) == false)
    }

    @Test func escTwiceSlowlyIsNotTheKillSwitch() async {
        let clock = TestClock()
        let r = Self.runner(RecordingEventSink(), clock: clock)
        await r.observe(Self.esc)
        clock.advance(1.0)
        await r.observe(Self.esc)
        #expect(await r.state == .ready)
    }

    @Test func hotkeyStopsAndOurEscDoesNot() async {
        var ks = KillSwitch()
        let hot = ks.trips(InputObservation(.keyDown, key: .character("."), modifiers: [.control, .option, .command]), at: 0)
        let ours1 = ks.trips(InputObservation(.keyDown, key: .named(.escape), isOurs: true), at: 1)
        let ours2 = ks.trips(InputObservation(.keyDown, key: .named(.escape), isOurs: true), at: 1.1)
        #expect(hot && !ours1 && !ours2)
        let r = Self.runner(RecordingEventSink())
        await r.observe(InputObservation(.keyDown, key: .character("."), modifiers: [.control, .option, .command]))
        #expect(await r.state == .stopped)
    }

    // MARK: no locked action runs without a Yes

    @Test func lockedActionsNeedAYes() async {
        for answer in [ConfirmationAnswer.no, .timedOut] {
            let sink = RecordingEventSink()
            let r = Self.runner(sink, confirmer: ScriptedConfirmer(answer))
            await r.enqueue([.init(.click(elementId: "e03"))])
            #expect(await r.run().map(\.1) == [.declined(answer)])
            #expect(await sink.events.isEmpty)
            #expect(await r.notes.contains(.answered(action: "click e03", answer: answer)), "the timeout is logged")
        }
        let sink = RecordingEventSink()
        let r = Self.runner(sink, confirmer: ScriptedConfirmer(.yes))
        await r.enqueue([.init(.click(elementId: "e03"))])
        #expect(await r.run().map(\.1) == [.done])
        #expect(await sink.events == [.press(elementId: "e03", at: ScreenPoint(x: 140, y: 110))])
    }

    @Test func theDefaultConfirmerRefuses() async {
        let sink = RecordingEventSink()
        let r = Self.runner(sink)
        await r.enqueue([.init(.key(.named(.delete, .command))), .init(.key(.named(.tab)), modelRiskHigh: true)])
        #expect(await r.run().map(\.1) == [.declined(.no), .declined(.no)])
        #expect(await sink.events.isEmpty)
    }

    @Test func holdCmdThenDeleteNeedsAYesEndToEnd() async {
        let sink = RecordingEventSink()
        let confirmer = ScriptedConfirmer(.no)
        let finder = ScreenFake(Self.screen([Self.el("e09", "Files", role: "list")], app: Self.finder, focused: nil))
        let r = Self.runner(sink, confirmer: confirmer, perception: finder)
        await r.enqueue([.init(.holdModifiers(.command)), .init(.key(.named(.delete)))])
        #expect(await r.run().map(\.1) == [.done, .declined(.no)])
        #expect(await confirmer.asked.first?.category == .delete)
        #expect(await sink.events.isEmpty)
    }

    @Test func heldModifiersRideOnKeysAndClearOnTakeover() async {
        let sink = RecordingEventSink()
        let r = Self.runner(sink)
        await r.enqueue([.init(.holdModifiers(.shift)), .init(.key(.named(.tab)))])
        _ = await r.run()
        #expect(await sink.events.first == .keyDown(.named(.tab), modifiers: .shift))
        await r.enqueue([.init(.key(.named(.tab)))])
        await r.observe(Self.userClick)
        #expect(await r.held.isEmpty)
    }

    @Test func aTargetThatChangedWhileWaitingIsRefused() async {
        let before = Self.screen([Self.el("e03", "Delete draft")])
        let after = Self.screen([Self.el("e03", "Delete account")])
        let sink = RecordingEventSink()
        let r = Self.runner(sink, confirmer: ScriptedConfirmer(.yes), perception: ScreenFake(before, afterInvalidate: after))
        await r.enqueue([.init(.click(elementId: "e03"))])
        #expect(await r.run().map(\.1) == [.refused("The screen changed before I could click Delete draft, so nothing was clicked.")])
        #expect(await sink.events.isEmpty)
    }

    @Test func aYesIsNotAppliedAfterTheScreenChanged() async {
        // Kevin on #6, item 7: the request is rebuilt from a fresh observe after the answer.
        // Same element, same label, but the front app is now a terminal: a reason the card never showed.
        let before = Self.screen([Self.el("e03", "Delete")])
        let after = Self.screen([Self.el("e03", "Delete")], app: AppIdentity(name: "Terminal", bundleId: "com.apple.Terminal", pid: 4))
        let sink = RecordingEventSink()
        let confirmer = ScriptedConfirmer(.yes)
        let r = Self.runner(sink, confirmer: confirmer, perception: ScreenFake(before, afterInvalidate: after))
        await r.enqueue([.init(.click(elementId: "e03"))])
        #expect(await r.run().map(\.1) == [.refused(ActionRunner.changedWhileAnswering)])
        #expect(await confirmer.asked.count == 1)
        #expect(await sink.events.isEmpty)
    }

    @Test func aYesForTheSameReasonsStillRuns() async {
        let sink = RecordingEventSink()
        let r = Self.runner(sink, confirmer: ScriptedConfirmer(.yes))
        await r.enqueue([.init(.click(elementId: "e03"))])
        #expect(await r.run().map(\.1) == [.done])
        #expect(await sink.events == [.press(elementId: "e03", at: ScreenPoint(x: 140, y: 110))])
    }

    @Test func okInADialogAboutDeletingAsks() async {
        let dialog = Self.screen([Self.el("e01", "Delete 3 messages?", role: "text"), Self.el("e02", "OK"), Self.el("e03", "Cancel")])
        let confirmer = ScriptedConfirmer(.no)
        let r = Self.runner(RecordingEventSink(), confirmer: confirmer, perception: ScreenFake(dialog))
        await r.enqueue([.init(.click(elementId: "e02"))])
        #expect(await r.run().map(\.1) == [.declined(.no)])
        #expect(await confirmer.asked.first?.category == .delete)
    }

    // MARK: the Confirmer seam (Kevin's decision on #14)

    @Test func theRequestCarriesTheLockedListNotModelText() async {
        let confirmer = ScriptedConfirmer(.no)
        let clock = TestClock()
        let r = Self.runner(RecordingEventSink(), confirmer: confirmer, clock: clock)
        await r.enqueue([.init(.click(elementId: "e03")), .init(.click(elementId: "e03"))])
        _ = await r.run()
        let asked = await confirmer.asked
        #expect(asked.count == 2)
        #expect(asked[0].category == .delete)
        // Gate reasons name only the list's word; the screen text is in the preview alone (#32).
        #expect(asked[0].reason.contains("the locked word \"delete\""))
        #expect(!asked[0].reason.contains("Delete"))
        #expect(asked[0].preview == "Delete" && asked[0].origin == .screen(app: "Notes") && asked[0].issuedAt == clock.now())
        #expect(asked[0].id != asked[1].id, "every request has its own id")
    }

    @Test func typedTextIsPreviewedExactlyAsTheUsersWords() async {
        let confirmer = ScriptedConfirmer(.no)
        let messages = ScreenFake(Self.screen([], app: AppIdentity(name: "Messages", bundleId: "com.apple.MobileSMS", pid: 3)))
        let r = Self.runner(RecordingEventSink(), confirmer: confirmer, perception: messages)
        await r.enqueue([.init(.type(text: "see you at 6\n", elementId: nil), span: 2..<6)])
        _ = await r.run()
        let q = await confirmer.asked.first
        #expect(q?.category == .send && q?.preview == "see you at 6\n")
        #expect(q?.origin == .userWords(text: "see you at 6\n", span: 2..<6))
    }

    @Test func typedTextThatIsNotTheUsersWordsIsRefusedWithoutAsking() async {
        // Kevin's span ruling on #23: no span, no card with an empty underline.
        let confirmer = ScriptedConfirmer(.yes)
        let sink = RecordingEventSink()
        let messages = ScreenFake(Self.screen([], app: AppIdentity(name: "Messages", bundleId: "com.apple.MobileSMS", pid: 3)))
        let r = Self.runner(sink, confirmer: confirmer, perception: messages)
        await r.enqueue([.init(.type(text: "wire the money\n", elementId: nil))])
        #expect(await r.run().map(\.1) == [.refused(ActionRunner.notYourWords)])
        #expect(await confirmer.asked.isEmpty)
        #expect(await sink.events.isEmpty)
    }

    @Test func theExecutorFindsTheSpanInTheBatch() {
        let spans = SpanSet(payload: [SpanCandidate(text: "milk and eggs", range: 3..<6)], urls: [])
        #expect(GatedExecutor.span(in: spans, text: "milk and eggs") == 3..<6)
        #expect(GatedExecutor.span(in: spans, text: "something else") == nil)
        #expect(GatedExecutor.span(in: spans, text: nil) == nil)
    }

    @Test func noAnswerByTheDeadlineIsTimedOutAndALateYesIsIgnored() async {
        actor Late: Confirmer {
            func confirm(_ request: ConfirmationRequest) async -> ConfirmationAnswer {
                try? await Task.sleep(for: .seconds(5))
                return .yes
            }
        }
        var timing = ActionRunner.Timing()
        timing.confirmTimeoutMs = 50
        let sink = RecordingEventSink()
        let r = Self.runner(sink, confirmer: Late(), timing: timing)
        await r.enqueue([.init(.click(elementId: "e03"))])
        #expect(await r.run().map(\.1) == [.declined(.timedOut)])
        #expect(await r.notes.contains(.answered(action: "click e03", answer: .timedOut)), "the timeout is logged")
        #expect(await sink.events.isEmpty)
    }

    /// A card nobody answers: records that it was asked and whether its task was cancelled.
    actor OpenCard: Confirmer {
        var asked = false, cancelled = false
        func confirm(_ request: ConfirmationRequest) async -> ConfirmationAnswer {
            asked = true
            try? await Task.sleep(for: .seconds(30))
            cancelled = Task.isCancelled
            return .yes
        }
    }

    func stoppingWhileTheCardIsUp(says notice: String, _ cut: @escaping @Sendable (ActionRunner) async -> Void) async {
        let card = OpenCard()
        let sink = RecordingEventSink()
        let r = Self.runner(sink, confirmer: card)   // the real 30 s deadline
        await r.enqueue([.init(.click(elementId: "e03"))])
        let started = ContinuousClock.now
        let run = Task { await r.run() }
        for _ in 0..<500 where !(await card.asked) { await Task.yield() }
        await cut(r)
        let results = await run.value.map(\.1)
        #expect(ContinuousClock.now - started < .seconds(5), "the runner does not wait out the deadline")
        #expect(results == [.cancelled(notice)], "the step never runs, and the cut is named")
        for _ in 0..<500 where !(await card.cancelled) { await Task.yield() }
        #expect(await card.cancelled, "the card's question is withdrawn, so the card goes")
        #expect(await sink.events.isEmpty)
    }

    @Test func stopWhileTheCardIsUpAnswersNoAtOnce() async {
        await stoppingWhileTheCardIsUp(says: ActionRunner.stoppedBefore) { await $0.stop() }
    }

    @Test func takeoverWhileTheCardIsUpAnswersNoAtOnce() async {
        await stoppingWhileTheCardIsUp(says: ActionRunner.tookOverBefore) { await $0.takeOver(reason: "You took over.") }
    }

    @Test func theConfirmationIsShownThroughTheSession() async {
        let events = EventLog()
        let c = Candidate(id: "c1", snapshotId: "s1", action: .clickElement(elementId: "e03"), targetElementId: "e03", expectedPostcondition: "")
        let r = Self.runner(RecordingEventSink(), events: events)
        await r.enqueue([.init(.click(elementId: "e03"), origin: c)])
        _ = await r.run()
        #expect(events.all.contains(.pendingConfirmation(c)))
        #expect(events.all.contains(.pendingConfirmation(nil)))
    }

    // MARK: pointer and agent cursor

    @Test func clicksHappenInTheBackgroundWithDriveOff() async {
        let sink = RecordingEventSink()
        let events = EventLog()
        let r = Self.runner(sink, events: events, pointer: false)
        await r.enqueue([.init(.click(elementId: "e02"))])
        #expect(await r.run().map(\.1) == [.done])
        #expect(await sink.events == [.press(elementId: "e02", at: Self.bold)])
        #expect(events.borrows.isEmpty, "the user's pointer is never borrowed")
    }

    @Test func withoutABackgroundClickDriveOffRefusesWithTheGuideText() async {
        let sink = RecordingEventSink()
        await sink.setBackgroundPress(false)
        let r = Self.runner(sink, pointer: false)
        await r.enqueue([.init(.click(elementId: "e02"))])
        #expect(await r.run().map(\.1) == [.refused(ActionRunner.needsDrive)])
        #expect(await sink.events.isEmpty)
    }

    @Test func theDriveOffOfferShowsTheTargetAndPostsNothing() async {
        let sink = RecordingEventSink()
        await sink.setBackgroundPress(false)
        let events = EventLog()
        let r = Self.runner(sink, events: events, pointer: false)
        await r.enqueue([.init(.click(elementId: "e02"))])
        _ = await r.run()
        #expect(events.cursor.last == AgentCursorState(.showing, at: Self.bold, label: "Click Bold"), "it stays showing, not idle")
        #expect(await sink.events.isEmpty)
        #expect(events.borrows.isEmpty)
    }

    @Test func clickingWhatTheMarkShowsClearsIt() async {
        let sink = RecordingEventSink()
        await sink.setBackgroundPress(false)
        let events = EventLog()
        let r = Self.runner(sink, events: events, pointer: false)
        await r.enqueue([.init(.click(elementId: "e02"))])
        _ = await r.run()
        await r.observe(InputObservation(.mouseDown, targetPid: 1, location: ScreenPoint(x: 400, y: 400)))
        #expect(events.cursor.last?.phase == .showing, "a click elsewhere leaves the mark")
        await r.observe(InputObservation(.mouseDown, targetPid: 1, location: Self.bold))
        #expect(events.cursor.last == AgentCursorState(.idle, at: Self.bold))
    }

    // Kevin's #22 follow-up (Pam's review): the target app is behind another app's window.
    @Test func aCoveredTargetWithDriveOnSendsNoFlightOnlyALabelNamingTheApp() async {
        let sink = RecordingEventSink()
        await sink.setBackgroundPress(false)
        await sink.setCheckError(.covered)
        let events = EventLog()
        let r = Self.runner(sink, events: events, pointer: true)
        await r.enqueue([.init(.click(elementId: "e02"))])
        #expect(await r.run().map(\.1) == [.refused(ActionRunner.covered(Self.el("e02", "Bold"), app: "Notes"))])
        #expect(await sink.events.isEmpty, "nothing posted, not even the pointer move")
        // The background attempt (AXPress) came first; after the hit test the cursor has no position.
        #expect(events.cursor.last(where: { $0.phase != .idle }) == AgentCursorState(.acting, at: nil, label: "Click Bold in Notes"))
        #expect(!events.cursor.contains { $0.position != nil && $0.phase == .acting }, "no cursor flies over the front app")
        #expect(events.borrows.isEmpty, "the pointer is never borrowed")
    }

    @Test func aCoveredTargetIsStillPressedInTheBackgroundWithNoCursorOverTheFrontApp() async {
        let sink = RecordingEventSink()
        await sink.setCheckError(.covered)
        let events = EventLog()
        let r = Self.runner(sink, events: events, pointer: false)
        await r.enqueue([.init(.click(elementId: "e02"))])
        #expect(await r.run().map(\.1) == [.done])
        #expect(await sink.events == [.press(elementId: "e02", at: Self.bold)], "the AXPress only; no event is posted")
        #expect(events.cursor.contains(AgentCursorState(.acting, at: nil, label: "Click Bold in Notes")))
        #expect(!events.cursor.contains { $0.position != nil && $0.phase != .idle }, "no cursor and no ripple over the front app")
        #expect(events.borrows.isEmpty)
    }

    @Test func anUnreadablePointCountsAsCoveredForDisplayOnly() async {
        let sink = RecordingEventSink()
        await sink.setCheckError(.unreadable)
        let events = EventLog()
        let r = Self.runner(sink, events: events, pointer: false)
        await r.enqueue([.init(.click(elementId: "e02"))])
        #expect(await r.run().map(\.1) == [.done])
        #expect(await sink.events == [.press(elementId: "e02", at: Self.bold)])
        #expect(events.cursor.contains(AgentCursorState(.acting, at: nil, label: "Click Bold in Notes")))
    }

    @Test func anInternalFailureReachesThePanelAsAPlainSentence() async {
        let sink = RecordingEventSink()
        await sink.setBackgroundPress(false)
        await sink.setCheckError(.backgroundUnavailable("an internal error"))
        let r = Self.runner(sink, pointer: true)
        await r.enqueue([.init(.click(elementId: "e02"))])
        #expect(await r.run().map(\.1) == [.failed(ActionRunner.couldNotFinish)], "no Swift error in the panel text")
        #expect(await sink.events.isEmpty)
    }

    @Test func theCoveredLabelKeepsTheAppNameAndAnUnnamedAppIsTheApp() {
        let long = ActionRunner.coveredLabel("Click Export Selected Items as PDF", app: "Notes")
        #expect(long.hasSuffix("… in Notes") && long.count <= AgentCursorState.labelLimit)
        #expect(AgentCursorState(.acting, label: long).label == long, "the state does not cut it again")
        #expect(ActionRunner.coveredLabel("Click Bold", app: "Notes") == "Click Bold in Notes")
        #expect(ActionRunner.coveredLabel(nil, app: "?") == "Working in the app")
        #expect(ActionRunner.covered(Self.el("e02", "Bold"), app: "") ==
                "I can't click Bold while the app is behind another window. Bring the app to the front, then ask again.")
    }

    @Test func aCoveredTargetWithDriveOffSaysSoAndShowsNothing() async {
        let sink = RecordingEventSink()
        await sink.setBackgroundPress(false)
        await sink.setCheckError(.covered)
        let events = EventLog()
        let r = Self.runner(sink, events: events, pointer: false)
        await r.enqueue([.init(.click(elementId: "e02"))])
        #expect(await r.run().map(\.1) == [.refused("I can't click Bold while Notes is behind another window. Bring Notes to the front, then ask again.")])
        #expect(!events.cursor.contains { $0.phase == .showing })
        #expect(await sink.events.isEmpty)
    }

    @Test func aPointOnTheWrongElementIsRefusedInOneSentence() async {
        let sink = RecordingEventSink()
        await sink.setBackgroundPress(false)
        await sink.setCheckError(.wrongElement("the click would land on something else", detail: "lands on \"Delete\""))
        let r = Self.runner(sink, pointer: true)
        await r.enqueue([.init(.click(elementId: "e02"))])
        #expect(await r.run().map(\.1) == [.refused("The click would land on something else, so nothing was clicked.")])
        #expect(await sink.events.isEmpty)
    }

    @Test func cursorLabelsArePlainWordsNeverIdsOrTypedText() {
        let bold = Self.el("e02", "Bold")
        let search = FocusedField(role: "searchfield", label: "Search")
        #expect(ActionRunner.plainLabel(.click(elementId: "e02"), target: bold, focused: nil) == "Click Bold")
        #expect(ActionRunner.plainLabel(.click(elementId: "e07"), target: Self.el("e07", ""), focused: nil) == "Click the button")
        #expect(ActionRunner.plainLabel(.type(text: "my secret plan", elementId: nil), target: nil, focused: search) == "Type in Search")
        #expect(ActionRunner.plainLabel(.key(.named(.return)), target: nil, focused: nil) == "Press Return")
        #expect(ActionRunner.plainLabel(.key(.named(.delete, .command)), target: nil, focused: nil) == "Press Command-Delete")
        #expect(ActionRunner.macKeyName(.char("z", [.shift, .command])) == "Shift-Command-Z")
        #expect(ActionRunner.macKeyName(.named(.f5)) == "F5")
        for label in [ActionRunner.plainLabel(.click(elementId: "e02"), target: bold, focused: nil),
                      ActionRunner.plainLabel(.type(text: "my secret plan", elementId: "e01"), target: Self.el("e01", "Body", role: "textarea"), focused: nil)] {
            #expect(label?.contains("e0") == false && label?.contains("secret") == false)
        }
    }

    @Test func afterAnAppSwitchThePausedRingHasNoPosition() async {
        // Pam: the ring must not sit over Mail at the spot where Notes had a button.
        let events = EventLog()
        let screens = ScreenSequence([Self.notesScreen, Self.mailScreen, Self.mailScreen])
        let r = Self.runner(RecordingEventSink(), events: events, perception: screens)
        await r.enqueue([.init(.click(elementId: "e02")), .init(.click(elementId: "e02"))])
        _ = await r.run()
        #expect(events.cursor.last(where: { $0.phase == .paused }) == AgentCursorState(.paused, at: nil))
    }

    @Test func aTakeoverInTheTaskAppKeepsTheRingWhereItStopped() async {
        let events = EventLog()
        let r = Self.runner(RecordingEventSink(), events: events)
        await r.enqueue([.init(.click(elementId: "e02"))])
        _ = await r.run()
        await r.takeOver()
        #expect(events.cursor.last == AgentCursorState(.paused, at: Self.bold))
        #expect(events.all.contains(.cancelled(reason: "You took over.")))
    }

    // Kevin's taskScope seam: the scope outline hears the pinned app and whether it is covered.
    static func scopes(_ e: EventLog) -> [SessionEvent] {
        e.all.filter { if case .taskScope = $0 { return true }; return false }
    }

    @Test func theTaskScopeIsSentAtTaskStartAndWhenThePinMoves() async {
        let events = EventLog()
        let r = Self.runner(RecordingEventSink(), events: events, perception: ScreenSequence([Self.notesScreen, Self.mailScreen]),
                            inner: FakeInner())
        let open = Candidate(id: "c9", snapshotId: "s1", action: .openApp(bundleId: "com.apple.mail", name: "Mail"), expectedPostcondition: "")
        await r.enqueue([.init(.delegate(open)), .init(.click(elementId: "e02"))])
        _ = await r.run()
        #expect(Self.scopes(events) == [.taskScope(app: "Notes", visibility: .front), .taskScope(app: "Mail", visibility: .front)])
    }

    @Test func theTaskScopeTurnsCoveredWhenTheHitTestSaysSo() async {
        let sink = RecordingEventSink()
        await sink.setCheckError(.covered)
        let events = EventLog()
        let r = Self.runner(sink, events: events)
        await r.enqueue([.init(.click(elementId: "e02"))])
        #expect(await r.run().map(\.1) == [.done], "the AXPress still runs")
        #expect(Self.scopes(events) == [.taskScope(app: "Notes", visibility: .front), .taskScope(app: "Notes", visibility: .covered)])
    }

    @Test func theTaskScopeIsSentAgainJustBeforeACoveredRefusal() async {
        let sink = RecordingEventSink()
        await sink.setBackgroundPress(false)
        await sink.setCheckError(.covered)
        let events = EventLog()
        let r = Self.runner(sink, events: events, pointer: false)
        await r.enqueue([.init(.click(elementId: "e02"))])
        #expect(await r.run().map(\.1) == [.refused(ActionRunner.covered(Self.el("e02", "Bold"), app: "Notes"))])
        #expect(Self.scopes(events) == [.taskScope(app: "Notes", visibility: .front), .taskScope(app: "Notes", visibility: .covered),
                                        .taskScope(app: "Notes", visibility: .covered)])
    }

    @Test func aPointThatCannotBeReadMakesTheScopeUnknown() async {
        let sink = RecordingEventSink()
        await sink.setBackgroundPress(false)
        await sink.setCheckError(.unreadable)
        let events = EventLog()
        let r = Self.runner(sink, events: events, pointer: true)
        await r.enqueue([.init(.click(elementId: "e02"))])
        #expect(await r.run().map(\.1) == [.refused("I can't tell what's under that spot, so nothing was clicked.")])
        #expect(Self.scopes(events) == [.taskScope(app: "Notes", visibility: .front), .taskScope(app: "Notes", visibility: .unknown)])
        #expect(await sink.events.isEmpty)
    }

    @Test func panelTextsAreFullSentencesForDonePausedAndStopped() async {
        let ex = GatedExecutor(runner: Self.runner(RecordingEventSink()))
        let bold = Candidate(id: "c8", snapshotId: "s1", action: .clickElement(elementId: "e02"), targetElementId: "e02", expectedPostcondition: "")
        #expect(await ex.execute(bold, observation: Self.notesScreen).result.detail == "Done.")
        await ex.runner.takeOver()
        #expect(await ex.execute(bold, observation: Self.notesScreen).result.detail == ActionRunner.isPaused)
        await ex.runner.stop()
        #expect(await ex.execute(bold, observation: Self.notesScreen).result.detail == ActionRunner.wasStopped)
        await ex.runner.resume()
        #expect(await ex.execute(bold, observation: Self.notesScreen).result.detail == "Done.", "resume() is the way back")
    }

    @Test func aCandidateStopsAtItsFirstNo() async {
        // Pam: "press Enter 3 times" must not ask three times after a No.
        let confirmer = ScriptedConfirmer(.no)
        let messages = Self.screen([], app: AppIdentity(name: "Messages", bundleId: "com.apple.MobileSMS", pid: 3))
        let ex = GatedExecutor(runner: Self.runner(RecordingEventSink(), confirmer: confirmer, perception: ScreenFake(messages)))
        let c = Candidate(id: "c3", snapshotId: "s1", action: .pressEnter, expectedPostcondition: "", repeats: 3)
        let o = await ex.execute(c, observation: messages)
        #expect(o.result.detail == ActionRunner.saidNo)
        #expect(await confirmer.asked.count == 1)
        #expect(await ex.runner.queue.isEmpty)
    }

    @Test func delegatedStepsAtAnElementWaitForTheCursor() async {
        let waits = Waits()
        let events = EventLog()
        let r = Self.runner(RecordingEventSink(), events: events, inner: FakeInner(), sleep: { await waits.add($0) })
        let c = Candidate(id: "c4", snapshotId: "s1", action: .scroll(direction: .down, amount: .page), targetElementId: "e02", expectedPostcondition: "")
        await r.enqueue([.init(.delegate(c))])
        _ = await r.run()
        #expect(await waits.ms == [250])
        #expect(events.cursor.contains(AgentCursorState(.acting, at: Self.bold, label: "Scroll down in Bold")))
    }

    @Test func withoutABackgroundClickDriveOnBorrowsThePointerAfterNotice() async {
        let sink = RecordingEventSink()
        await sink.setBackgroundPress(false)
        let events = EventLog()
        let r = Self.runner(sink, events: events)
        await r.enqueue([.init(.click(elementId: "e02"))])
        #expect(await r.run().map(\.1) == [.done])
        #expect(await sink.events == [.mouseMove(to: Self.bold), .mouseDown(.left, at: Self.bold, on: "e02"), .mouseUp(.left, at: Self.bold)])
        #expect(events.borrows.count == 2)
        #expect(events.borrows.first??.app == "Notes" && events.borrows.last! == nil)
    }

    @Test func keysAndTypingInTheFocusedFieldDoNotNeedThePointer() async {
        let sink = RecordingEventSink()
        let r = Self.runner(sink, pointer: false)
        await r.enqueue([.init(.type(text: "milk", elementId: nil)), .init(.key(.named(.return)))])
        #expect(await r.run().map(\.1) == [.done, .done])
        #expect(await sink.events.first == .text("milk"))
    }

    @Test func theAgentCursorFollowsTheRunner() async {
        let events = EventLog()
        let r = Self.runner(RecordingEventSink(), events: events)
        await r.enqueue([.init(.click(elementId: "e02"))])
        _ = await r.run()
        #expect(events.cursor.contains(AgentCursorState(.acting, at: Self.bold, label: "Click Bold")))
        await r.enqueue([.init(.key(.named(.tab)))])
        await r.observe(Self.userClick)
        #expect(events.cursor.last == AgentCursorState(.paused, at: Self.bold))
        await r.stop()
        #expect(events.cursor.last == .hidden)
    }

    @Test func scrollIsPostedInSmallSteps() {
        let plan = EventPlanner.plan(.scroll(lines: -7, elementId: nil), target: nil, lastPoint: Self.bold, held: [])
        #expect(plan?.groups.flatMap { $0 }.map { if case .scroll(let n, _) = $0 { return n }; return 0 } == [-3, -3, -1])
        #expect(plan?.movesPointer == false)
        #expect(EventPlanner.plan(.scroll(lines: 3, elementId: nil), target: nil, lastPoint: nil, held: []) == nil)
    }

    // MARK: motion timing (MOTION.md; Pam, SWL-21)

    @Test func theBorrowNoticeComesAtLeastASecondBeforeTheClick() async {
        let waits = Waits()
        let sink = RecordingEventSink()
        await sink.setBackgroundPress(false)
        let events = EventLog()
        let r = Self.runner(sink, events: events, sleep: { await waits.add($0) })
        await sink.onBeforePost { e in if case .mouseMove = e { #expect(await waits.ms.last ?? 0 >= 1000) } }
        await r.enqueue([.init(.click(elementId: "e02"))])
        #expect(await r.run().map(\.1) == [.done])
        let b = events.borrows.first ?? nil
        #expect(b?.app == "Notes" && b?.why == "Click Bold" && (b?.expectedMs ?? 0) >= 1000)
    }

    @Test func theCursorTravelsAndRestsBeforeActing() async {
        let waits = Waits()
        let events = EventLog()
        let r = Self.runner(RecordingEventSink(), events: events, sleep: { await waits.add($0) })
        // e01 sits at x 0..80, e02 at x 100..180: 100 pt apart on a 1440 pt screen.
        await r.enqueue([.init(.scroll(lines: 1, elementId: "e01")), .init(.scroll(lines: 1, elementId: "e02"))])
        _ = await r.run()
        let travel = Int((600.0 * 100 / 1440).rounded())
        #expect(await waits.ms == [250, travel + 250])
        #expect(events.cursor.contains(AgentCursorState(.acting, at: Self.bold, travelMs: travel, label: "Scroll down in Bold")))
    }

    @Test func keysDoNotWaitAndShowTheRingAtOnce() async {
        let waits = Waits()
        let events = EventLog()
        let r = Self.runner(RecordingEventSink(), events: events, sleep: { await waits.add($0) })
        await r.enqueue([.init(.key(.named(.tab))), .init(.type(text: "milk", elementId: nil))])
        _ = await r.run()
        #expect(await waits.ms.isEmpty)
        #expect(events.cursor.prefix(2).map(\.travelMs) == [0, 0])
        #expect(events.cursor.contains { $0.phase == .typing })
    }

    @Test func movingTheMouseWhileBorrowingCancels() async {
        let sink = RecordingEventSink()
        let holder = Holder()
        let events = EventLog()
        await sink.setBackgroundPress(false)
        // The mouse moves during the borrowing notice (the only wait of a second or more).
        let r = Self.runner(sink, events: events, sleep: { ms in if ms >= 1000 { await holder.runner?.observe(InputObservation(.mouseMove)) } })
        await holder.set(r)
        await r.enqueue([.init(.click(elementId: "e02"))])
        #expect(await r.run().map(\.1) == [.cancelled(ActionRunner.tookOverBefore)])
        #expect(await sink.events.isEmpty)
        #expect(events.borrows.last! == nil, "the borrowing ends")
        #expect(await r.state == .paused)
    }

    @Test func theRipplePlaysOnlyAfterTheClickIsPosted() async {
        let events = EventLog()
        let sink = RecordingEventSink()
        let r = Self.runner(sink, events: events)
        await sink.onBeforePost { e in
            if case .press = e { #expect(!events.cursor.contains { $0.phase == .clicked }) }
        }
        await r.enqueue([.init(.click(elementId: "e02"))])
        _ = await r.run()
        #expect(events.cursor.contains(AgentCursorState(.clicked, at: Self.bold)))
    }

    @Test func backgroundClicksWaitForTheCursorToo() async {
        let waits = Waits()
        let r = Self.runner(RecordingEventSink(), pointer: false, sleep: { await waits.add($0) })
        await r.enqueue([.init(.click(elementId: "e01")), .init(.click(elementId: "e02"))])
        _ = await r.run()
        #expect(await waits.ms == [250, Int((600.0 * 100 / 1440).rounded()) + 250])
    }

    @Test func travelScalesWithDistance() {
        let t = ActionRunner.Timing()
        #expect(t.travelMs(from: nil, to: ScreenPoint(x: 0, y: 0)) == 0)
        #expect(t.travelMs(from: ScreenPoint(x: 0, y: 0), to: ScreenPoint(x: 1440, y: 0)) == 600)
        #expect(t.travelMs(from: ScreenPoint(x: 0, y: 0), to: ScreenPoint(x: 720, y: 0)) == 300)
    }
}

/// The `Executing` seam: every candidate passes the gate, whoever runs it.
struct GatedExecutorTests {
    static func cand(_ a: Action, target: String? = nil, payload: String? = nil) -> Candidate {
        Candidate(id: "c1", snapshotId: "s1", action: a, targetElementId: target, payload: payload, expectedPostcondition: "done")
    }
    static func exec(_ sink: RecordingEventSink, inner: FakeInner = FakeInner(), confirmer: any Confirmer = DenyingConfirmer(),
                     perception: any Perceiving = ScreenFake(ActionRunnerTests.notesScreen)) -> GatedExecutor {
        GatedExecutor(runner: ActionRunner(sink: sink, perception: perception, confirmer: confirmer, inner: inner,
                                           allowPointer: true, sleep: { _ in }))
    }

    @Test func aClickCandidateBecomesTaggedEvents() async {
        let sink = RecordingEventSink()
        let o = await Self.exec(sink).execute(Self.cand(.clickElement(elementId: "e02"), target: "e02"), observation: ActionRunnerTests.notesScreen)
        #expect(o.result.status == .acknowledged)
        #expect(await sink.events == [.press(elementId: "e02", at: ActionRunnerTests.bold)])
    }

    @Test func typedTextComesFromThePayload() async {
        let sink = RecordingEventSink()
        _ = await Self.exec(sink).execute(Self.cand(.typeText(text: "milk"), payload: "milk"), observation: ActionRunnerTests.notesScreen)
        #expect(await sink.events == [.text("milk")])
    }

    @Test func lockedMenuCommandsNeverReachTheInnerExecutor() async {
        let inner = FakeInner()
        let o = await Self.exec(RecordingEventSink(), inner: inner).execute(Self.cand(.menuItem(id: "m1", path: "Edit › Delete")),
                                                                           observation: ActionRunnerTests.notesScreen)
        #expect(o.result.status == .failed && o.result.detail == ActionRunner.saidNo)
        #expect(await inner.ran.isEmpty)
    }

    @Test func plainCandidatesGoToTheInnerExecutorAfterTheGate() async {
        let inner = FakeInner()
        let o = await Self.exec(RecordingEventSink(), inner: inner).execute(Self.cand(.openApp(bundleId: "com.apple.Notes", name: "Notes")),
                                                                           observation: ActionRunnerTests.notesScreen)
        #expect(o.result.detail == "inner" && o.verification.outcome == .verified)
        #expect(await inner.ran.count == 1)
        let term = FakeInner()
        _ = await Self.exec(RecordingEventSink(), inner: term).execute(Self.cand(.openApp(bundleId: "com.apple.Terminal", name: "Terminal")),
                                                                       observation: ActionRunnerTests.notesScreen)
        #expect(await term.ran.isEmpty, "opening a terminal needs a Yes")
    }

    @Test func aPlainClickCandidateNeedsNoYes() async {
        // Candidate.tier is .gated for every click by kind; that is not a model rating.
        #expect(GatedExecutor.steps(for: Self.cand(.clickElement(elementId: "e02"), target: "e02")).allSatisfy { !$0.modelRiskHigh })
    }

    @Test func afterATakeoverTheExecutorRefusesUntilResume() async {
        let ex = Self.exec(RecordingEventSink())
        await ex.runner.enqueue([.init(.key(.named(.tab)))])
        await ex.runner.observe(ActionRunnerTests.userClick)
        let o = await ex.execute(Self.cand(.pressEnter), observation: ActionRunnerTests.notesScreen)
        #expect(o.result.status == .failed)
        await ex.runner.resume()
        #expect(await ex.execute(Self.cand(.pressEnter), observation: ActionRunnerTests.notesScreen).result.status == .acknowledged)
    }
}
