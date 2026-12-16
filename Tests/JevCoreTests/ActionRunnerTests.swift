import Foundation
import Testing
@testable import JevCore

/// A confirmer that answers as scripted and can run something while the "card" is open.
actor ScriptedConfirmer: Confirmer {
    var answer: ConfirmationAnswer
    var asked: [ConfirmationRequest] = []
    private var whileOpen: (@Sendable () async -> Void)?
    init(_ answer: ConfirmationAnswer, whileOpen: (@Sendable () async -> Void)? = nil) { self.answer = answer; self.whileOpen = whileOpen }
    func setWhileOpen(_ f: @escaping @Sendable () async -> Void) { whileOpen = f }
    func confirm(_ request: ConfirmationRequest) async -> ConfirmationAnswer {
        asked.append(request)
        if let whileOpen { await whileOpen() }
        return answer
    }
}

final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var t = 100.0
    func now() -> Double { lock.withLock { t } }
    func advance(_ s: Double) { lock.withLock { t += s } }
}

struct ActionRunnerTests {
    static func el(_ id: String, _ text: String, role: String = "button", editable: Bool = false, secure: Bool = false, x: Double = 100) -> Element {
        Element(id: id, role: role, text: text, where: "center", editable: editable, secure: secure,
                frame: Frame(x: x, y: 100, width: 80, height: 20))
    }
    static let notes = FrontApp(bundleId: "com.apple.Notes", name: "Notes")
    static let body = el("e01", "Body", role: "textarea", editable: true, x: 0)
    static let lookup = StaticElementLookup([body, el("e02", "Bold"), el("e03", "Delete")], focusedId: "e01", app: notes)

    static func runner(_ sink: RecordingEventSink, confirmer: any Confirmer = DenyingConfirmer(), cursor: RecordingCursorDisplay? = nil,
                       lookup: any ElementLookup = lookup, pointer: Bool = true, clock: TestClock = TestClock(),
                       sleep: @escaping @Sendable (Int) async -> Void = { _ in }) -> ActionRunner {
        ActionRunner(sink: sink, elements: lookup, confirmer: confirmer, cursor: cursor, allowPointer: pointer,
                     now: { clock.now() }, sleep: sleep)
    }
    static let userMove = InputObservation(.mouseMove)
    static let esc = InputObservation(.keyDown, key: .named(.escape))

    // MARK: B2. Takeover after the safety decision; takeover cancels every queued action.

    @Test func takeoverWhileTheCardIsOpenCancelsEvenAfterYes() async {
        let sink = RecordingEventSink()
        let confirmer = ScriptedConfirmer(.yes)
        let r = Self.runner(sink, confirmer: confirmer)
        await confirmer.setWhileOpen { await r.observe(Self.userMove) }
        await r.enqueue([.init(.click(elementId: "e03")), .init(.key(.named(.tab)))])
        let results = await r.run()
        #expect(results.map(\.1) == [.cancelled("you took over before it ran")])
        #expect(await sink.events.isEmpty)
        #expect(await r.queue.isEmpty)
        #expect(await r.state == .paused)
    }

    @Test func takeoverMidQueueCancelsEveryQueuedAction() async {
        let sink = RecordingEventSink()
        let r = Self.runner(sink)
        await sink.onBeforePost { e in if case .keyDown(.character("b"), _) = e { await r.observe(Self.userMove) } }
        await r.enqueue([.init(.key(.char("a"))), .init(.key(.char("b"))), .init(.key(.char("c"))), .init(.key(.char("d")))])
        let results = await r.run()
        #expect(results.map(\.1) == [.done, .done])
        // The "b" press was already under way: its key up still follows, so nothing is left held.
        #expect(await sink.events == [.keyDown(.character("a"), modifiers: []), .keyUp(.character("a"), modifiers: []),
                                      .keyDown(.character("b"), modifiers: []), .keyUp(.character("b"), modifiers: [])])
        #expect(await r.notes.contains(.tookOver(dropped: 2)))
        #expect(await r.state == .paused)
    }

    @Test func takeoverStopsLongTypingBetweenChunks() async {
        let sink = RecordingEventSink()
        let r = Self.runner(sink)
        await sink.onBeforePost { _ in await r.observe(InputObservation(.keyDown, key: .character("x"))) }
        await r.enqueue([.init(.type(text: String(repeating: "a", count: 45), elementId: nil))])
        let results = await r.run()
        #expect(results.map(\.1) == [.cancelled("you took over during the action")])
        #expect(await sink.events.count == 1)
    }

    @Test func neverResumesByItself() async {
        let sink = RecordingEventSink()
        let r = Self.runner(sink)
        await r.enqueue([.init(.key(.named(.tab)))])
        await r.observe(Self.userMove)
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

    @Test func idleInputIsNotATakeover() async {
        let r = Self.runner(RecordingEventSink())
        await r.observe(Self.userMove)
        #expect(await r.state == .ready)
    }

    // MARK: kill switch

    @Test func escTwiceStops() async {
        let clock = TestClock()
        let cursor = RecordingCursorDisplay()
        let r = Self.runner(RecordingEventSink(), cursor: cursor, clock: clock)
        await r.enqueue([.init(.key(.named(.tab)))])
        await r.observe(Self.esc)
        #expect(await r.state == .paused, "the first Esc is a takeover")
        clock.advance(0.3)
        await r.observe(Self.esc)
        #expect(await r.state == .stopped)
        #expect(await cursor.last == .hidden)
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
        #expect(await sink.events.count == 3)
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
        let lookup = StaticElementLookup([Self.el("e09", "Files", role: "list")], focusedId: "e09",
                                         app: FrontApp(bundleId: "com.apple.finder", name: "Finder"))
        let r = Self.runner(sink, confirmer: confirmer, lookup: lookup)
        await r.enqueue([.init(.holdModifiers(.command)), .init(.key(.named(.delete)))])
        #expect(await r.run().map(\.1) == [.done, .declined(.no)])
        #expect(await confirmer.asked.first?.findings.map(\.category) == [.delete])
        #expect(await sink.events.isEmpty)
    }

    @Test func heldModifiersRideOnKeysAndClearOnTakeover() async {
        let sink = RecordingEventSink()
        let r = Self.runner(sink)
        await r.enqueue([.init(.holdModifiers(.shift)), .init(.key(.named(.tab)))])
        _ = await r.run()
        #expect(await sink.events.first == .keyDown(.named(.tab), modifiers: .shift))
        await r.enqueue([.init(.key(.named(.tab)))])
        await r.observe(Self.userMove)
        #expect(await r.held.isEmpty)
    }

    @Test func aTargetThatChangedWhileWaitingIsRefused() async {
        actor Shifting: ElementLookup {
            var calls = 0
            func element(id: String) async -> Element? {
                calls += 1
                return ActionRunnerTests.el(id, calls == 1 ? "Delete draft" : "Delete account")
            }
            func focusedElement() async -> Element? { nil }
            func frontApp() async -> FrontApp? { ActionRunnerTests.notes }
        }
        let sink = RecordingEventSink()
        let r = Self.runner(sink, confirmer: ScriptedConfirmer(.yes), lookup: Shifting())
        await r.enqueue([.init(.click(elementId: "e03"))])
        #expect(await r.run().map(\.1) == [.refused("element e03 changed while waiting for your answer")])
        #expect(await sink.events.isEmpty)
    }

    // MARK: pointer and agent cursor

    @Test func clicksNeedDriveModeAndAreAnnounced() async {
        let off = RecordingEventSink()
        let r1 = Self.runner(off, pointer: false)
        await r1.enqueue([.init(.click(elementId: "e02"))])
        if case .refused? = await r1.run().first?.1 {} else { Issue.record("a click must be refused with Drive mode off") }
        #expect(await off.events.isEmpty)

        let on = RecordingEventSink()
        let r2 = Self.runner(on)
        await r2.enqueue([.init(.click(elementId: "e02"))])
        _ = await r2.run()
        let p = ScreenPoint(x: 140, y: 110)
        #expect(await on.events == [.mouseMove(to: p), .mouseDown(.left, at: p), .mouseUp(.left, at: p)])
        let notes = await r2.notes
        let warn = notes.firstIndex { if case .borrowingPointer = $0 { return true }; return false }
        let post = notes.firstIndex { if case .posted = $0 { return true }; return false }
        #expect(warn != nil && post != nil && warn! < post!)
        #expect(notes.last == .borrowEnded)
    }

    // MARK: motion timing (MOTION.md; Pam, SWL-21)

    actor Waits { var ms: [Int] = []; func add(_ n: Int) { ms.append(n) } }

    @Test func theBorrowNoticeComesAtLeastASecondBeforeTheClick() async {
        let waits = Waits()
        let sink = RecordingEventSink()
        let r = Self.runner(sink, sleep: { await waits.add($0) })
        await sink.onBeforePost { _ in #expect(await waits.ms.reduce(0, +) >= 1000) }
        await r.enqueue([.init(.click(elementId: "e02"))])
        #expect(await r.run().map(\.1) == [.done])
        if case .borrowingPointer(let app, let why, let ms)? = await r.notes.first(where: { if case .borrowingPointer = $0 { return true }; return false }) {
            #expect(app == "Notes" && why == "click e02" && ms >= 1000)
        } else { Issue.record("no borrowing notice") }
    }

    @Test func theCursorTravelsAndRestsBeforeActing() async {
        let waits = Waits()
        let cursor = RecordingCursorDisplay()
        let r = Self.runner(RecordingEventSink(), cursor: cursor, sleep: { await waits.add($0) })
        // e01 sits at x 0..80, e02 at x 100..180: 100 pt apart on a 1440 pt screen.
        await r.enqueue([.init(.scroll(lines: 1, elementId: "e01")), .init(.scroll(lines: 1, elementId: "e02"))])
        _ = await r.run()
        let travel = Int((600.0 * 100 / 1440).rounded())
        #expect(await waits.ms == [250, travel + 250])
        #expect(await cursor.states.contains(AgentCursorState(.acting, at: ScreenPoint(x: 140, y: 110), travelMs: travel)))
    }

    @Test func keysDoNotWaitAndShowTheRingAtOnce() async {
        let waits = Waits()
        let cursor = RecordingCursorDisplay()
        let r = Self.runner(RecordingEventSink(), cursor: cursor, sleep: { await waits.add($0) })
        await r.enqueue([.init(.key(.named(.tab))), .init(.type(text: "milk", elementId: nil))])
        _ = await r.run()
        #expect(await waits.ms.isEmpty)
        #expect(await cursor.states.first == AgentCursorState(.acting, at: ScreenPoint(x: 40, y: 110), travelMs: 0))
    }

    @Test func movingTheMouseWhileBorrowingCancels() async {
        let sink = RecordingEventSink()
        let holder = Holder()
        let r = Self.runner(sink, sleep: { _ in await holder.runner?.observe(Self.userMove) })
        await holder.set(r)
        await r.enqueue([.init(.click(elementId: "e02"))])
        #expect(await r.run().map(\.1) == [.cancelled("you took over before it ran")])
        #expect(await sink.events.isEmpty)
        #expect(await r.notes.last == .borrowEnded)
        #expect(await r.state == .paused)
    }
    actor Holder { var runner: ActionRunner?; func set(_ r: ActionRunner) { runner = r } }

    @Test func theRipplePlaysOnlyAfterTheClickIsPosted() async {
        let cursor = RecordingCursorDisplay()
        let sink = RecordingEventSink()
        let r = Self.runner(sink, cursor: cursor)
        await sink.onBeforePost { e in
            if case .mouseUp = e { #expect(await !cursor.states.contains { $0.phase == .clicked }) }
        }
        await r.enqueue([.init(.click(elementId: "e02"))])
        _ = await r.run()
        #expect(await cursor.states.contains(AgentCursorState(.clicked, at: ScreenPoint(x: 140, y: 110))))
    }

    @Test func travelScalesWithDistance() {
        let t = ActionRunner.Timing()
        #expect(t.travelMs(from: nil, to: ScreenPoint(x: 0, y: 0)) == 0)
        #expect(t.travelMs(from: ScreenPoint(x: 0, y: 0), to: ScreenPoint(x: 1440, y: 0)) == 600)
        #expect(t.travelMs(from: ScreenPoint(x: 0, y: 0), to: ScreenPoint(x: 720, y: 0)) == 300)
    }

    @Test func keysAndTypingInTheFocusedFieldDoNotNeedThePointer() async {
        let sink = RecordingEventSink()
        let r = Self.runner(sink, pointer: false)
        await r.enqueue([.init(.type(text: "milk", elementId: nil)), .init(.key(.named(.return)))])
        #expect(await r.run().map(\.1) == [.done, .done])
        #expect(await sink.events.first == .text("milk"))
    }

    @Test func theAgentCursorFollowsTheRunner() async {
        let cursor = RecordingCursorDisplay()
        let sink = RecordingEventSink()
        let r = Self.runner(sink, cursor: cursor)
        await r.enqueue([.init(.click(elementId: "e02"))])
        _ = await r.run()
        #expect(await cursor.states.contains(AgentCursorState(.acting, at: ScreenPoint(x: 140, y: 110))))
        await r.enqueue([.init(.key(.named(.tab)))])
        await r.observe(Self.userMove)
        #expect(await cursor.last == AgentCursorState(.paused, at: ScreenPoint(x: 140, y: 110)))
        await r.stop()
        #expect(await cursor.last == .hidden)
    }

    @Test func scrollIsPostedInSmallSteps() {
        let plan = EventPlanner.plan(.scroll(lines: -7, elementId: nil), target: nil, focused: Self.body, held: [])
        #expect(plan?.groups.flatMap { $0 }.map { if case .scroll(let n, _) = $0 { return n }; return 0 } == [-3, -3, -1])
        #expect(plan?.movesPointer == false)
    }
}
