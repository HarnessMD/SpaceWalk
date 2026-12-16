import Foundation
import Synchronization
import Testing
@testable import JevCore

/// Typed requests through the real decider router and the real runner, on a scripted screen with the
/// recording sink: nothing is posted anywhere.
struct TypedSessionTests {
    final class Box: Sendable { let events = Mutex<[SessionEvent]>([]) }

    static func make(_ elements: [Element], _ decider: any Decider, answer: ConfirmationAnswer = .no) async -> (TypedSession, ActionRunner, RecordingEventSink, ScriptedConfirmer, Box) {
        let screen = TypedScreen(elements), sink = RecordingEventSink(), confirmer = ScriptedConfirmer(answer), box = Box()
        // The screen does what the events ask of it.
        await sink.onBeforePost { event in
            screen.state.withLock { s in
                switch event {
                case .press(let id, _) where id == "e01": s.elements.append(TypedLoopTests.field)
                case .text(let t): s.field += t
                default: break
                }
            }
        }
        let runner = ActionRunner(sink: sink, perception: screen, confirmer: confirmer, sleep: { _ in })
        var limits = TypedLoop.Limits(); limits.settleMs = 0; limits.waitMs = 0
        let router = SwappableDecider(localDefault: decider, credentials: InMemoryCredentialStore())
        let session = TypedSession(perception: screen, decider: router, limits: limits) { e in box.events.withLock { $0.append(e) } }
        session.attach(runner)
        return (session, runner, sink, confirmer, box)
    }
    static func notices(_ box: Box) -> [String] { box.events.withLock { $0.compactMap { if case .notice(let s) = $0 { s } else { nil } } } }
    static func results(_ box: Box) -> [ActionResult] { box.events.withLock { $0.compactMap { if case .executed(_, let o) = $0 { o.result } else { nil } } } }

    @Test func aTypedRequestRunsThroughTheRealRunner() async {
        let words = "make a new note and type olive oil", text = Spans.extract(from: words).payload.first!.text
        let (session, runner, sink, _, box) = await Self.make([TypedLoopTests.button], ScriptedDecider([.pick("click_element"), .pick("type_text", span: text), .done]))
        await session.replan(words)
        let typed = await sink.events.compactMap { if case .text(let t) = $0 { t } else { nil } }.joined()
        #expect(typed == text)
        #expect(Self.results(box).map(\.status) == [.acknowledged, .acknowledged])
        #expect(Self.notices(box).isEmpty)
        #expect(await runner.state == .ready)
    }

    @Test func aRefusedStepEndsTheLoopThroughTheRealRunner() async {
        // The control changes between the decision and the step, so the runner refuses it.
        let screen = Mutex<TypedScreen?>(nil)
        let decider = ScriptedDecider([.pick("click_element")]) { screen.withLock { $0 }?.state.withLock { $0.elements[0].text = "Archive" } }
        let shown = TypedScreen([TypedLoopTests.button]); screen.withLock { $0 = shown }
        let sink = RecordingEventSink(), runner = ActionRunner(sink: sink, perception: shown, sleep: { _ in }), box = Box()
        let session = TypedSession(perception: shown, decider: decider) { e in box.events.withLock { $0.append(e) } }
        session.attach(runner)
        await session.replan("new note")
        #expect(await sink.events.isEmpty)
        #expect(Self.results(box).map(\.status) == [.failed], "one step, not retried")
        #expect(Self.notices(box).isEmpty, "the step's own sentence is enough")
    }

    @Test func aNoToAHighRiskStepEndsTheLoop() async {
        let (session, _, sink, confirmer, box) = await Self.make([TypedLoopTests.button], ScriptedDecider([.pick("click_element", risk: .high)]))
        await session.replan("new note")
        #expect(await confirmer.asked.count == 1, "the model's high risk asks first")
        #expect(await sink.events.isEmpty)
        #expect(Self.results(box).map(\.detail) == [ActionRunner.saidNo])
    }

    @Test func aDecisionFromBeforeAStopNeverRunsEvenAfterResume() async {
        let held = Mutex<ActionRunner?>(nil)
        let (session, runner, sink, _, box) = await Self.make([TypedLoopTests.button], ScriptedDecider([.pick("click_element")]) {
            let runner = held.withLock { $0 }
            await runner?.stop(); await runner?.resume()
        })
        held.withLock { $0 = runner }
        await session.replan("new note")
        #expect(await sink.events.isEmpty && Self.results(box).isEmpty && Self.notices(box).isEmpty)
        // The runner holds the same line by itself.
        let before = await runner.mark
        await runner.stop(); await runner.resume()
        #expect(await runner.enqueue([.init(.click(elementId: "e01"))], since: before) == false)
        #expect(await runner.enqueue([.init(.click(elementId: "e01"))], since: runner.mark))
    }

    @Test func aNewRequestReplacesTheOneThatIsDeciding() async {
        let held = Mutex<TypedSession?>(nil), sent = Mutex(false), second = Mutex<Task<Void, Never>?>(nil)
        let (session, _, sink, _, box) = await Self.make([TypedLoopTests.button], ScriptedDecider([.pick("click_element"), .vision]) {
            guard !sent.withLock({ let was = $0; $0 = true; return was }) else { return }
            let session = held.withLock { $0 }
            second.withLock { $0 = Task { await session?.replan("something else") } }
            try? await Task.sleep(for: .milliseconds(50))
        })
        held.withLock { $0 = session }
        await session.replan("new note")
        await second.withLock { $0 }?.value
        #expect(await sink.events.isEmpty, "the first request's decision came too late")
        #expect(Self.notices(box) == ["I couldn't find what I need on screen, so I stopped."], "only the second request reports")
    }

    /// On a screen where the user can move to Mail while a step is being decided.
    static func background(_ script: [ScriptedDecider.Choice], drive: Bool = false, onDecide: @escaping @Sendable (TypedScreen, Int) async -> Void) async -> (TypedSession, ActionRunner, RecordingEventSink, TypedScreen, Box) {
        let screen = TypedScreen([TypedLoopTests.button]), sink = RecordingEventSink(), box = Box(), asked = Mutex(0)
        let runner = ActionRunner(sink: sink, perception: screen, confirmer: ScriptedConfirmer(.yes), allowPointer: drive, sleep: { _ in })
        var limits = TypedLoop.Limits(); limits.settleMs = 0; limits.waitMs = 0
        let decider = ScriptedDecider(script) { await onDecide(screen, asked.withLock { $0 += 1; return $0 }) }
        let session = TypedSession(perception: screen, decider: decider, limits: limits) { e in box.events.withLock { $0.append(e) } }
        session.attach(runner)
        return (session, runner, sink, screen, box)
    }

    @Test func theTaskStaysInItsAppWhileTheUserIsInAnother() async {
        let (session, runner, _, _, box) = await Self.background([.pick("click_element"), .pick("click_element")]) { screen, n in
            if n == 2 { screen.state.withLock { $0.front = TypedScreen.mail } }
        }
        await session.replan("new note")
        #expect(await runner.taskApp == TypedScreen.notes)
        #expect(Self.results(box).allSatisfy { $0.status == .acknowledged })
    }

    @Test func anAppThatQuitsEndsTheRequestWithASentence() async {
        let (session, _, _, _, box) = await Self.background([.pick("click_element"), .wait]) { screen, n in
            if n == 2 { screen.state.withLock { $0.quit = true } }
        }
        await session.replan("new note")
        #expect(Self.notices(box) == ["I can't read Notes right now, so I stopped."])
    }

    @Test func aStepDecidedInOneAppNeverRunsInAnother() async {
        // The user clicks over to Mail while the first step, Return, is being decided for Notes.
        let (session, runner, _, _, box) = await Self.background([.pick("press_enter"), .vision]) { screen, n in
            if n == 1 { screen.state.withLock { $0.front = TypedScreen.mail } }
        }
        await session.replan("press enter")
        #expect(Self.results(box).map(\.status) == [.acknowledged], "it ran in Notes, behind Mail")
        #expect(await runner.pinnedApp == TypedScreen.notes)
    }

    @Test func inDriveModeAStepDecidedInTheAppBeforeIsStopped() async {
        let (session, _, sink, _, box) = await Self.background([.pick("press_enter"), .vision], drive: true) { screen, n in
            if n == 1 { screen.state.withLock { $0.front = TypedScreen.mail } }
        }
        await session.replan("press enter")
        #expect(await sink.events.isEmpty)
        #expect(Self.results(box).map(\.status) == [.failed])
    }

    // MARK: Dry run

    static func dry(_ elements: [Element], _ script: [ScriptedDecider.Choice], answer: ConfirmationAnswer = .no) async -> (TypedSession, TypedScreen, Box) {
        let screen = TypedScreen(elements), box = Box()
        let runner = ActionRunner(sink: DryRunSink(showMs: 0), perception: screen, confirmer: ScriptedConfirmer(answer), inner: DryRunExecutor(), sleep: { _ in })
        var limits = TypedLoop.Limits(); limits.settleMs = 0; limits.waitMs = 0
        let session = TypedSession(perception: screen, decider: ScriptedDecider(script), limits: limits, dryRun: true) { e in box.events.withLock { $0.append(e) } }
        session.attach(runner)
        return (session, screen, box)
    }

    @Test func aDryRunEndsWithTheStepsItShowed() async {
        let words = "make a new note and type olive oil", text = Spans.extract(from: words).payload.first!.text
        let (session, _, box) = await Self.dry([TypedLoopTests.button, TypedLoopTests.field], [.pick("click_element"), .pick("type_text", span: text), .done])
        await session.replan(words)
        #expect(Self.notices(box) == ["Dry run, nothing was sent. 1. Click New Note. 2. Type “\(text)” in Title."])
    }

    @Test func aDryRunShowsARepeatedStepOnce() async {
        // The screen never answers, so the decider asks for the same step for ever.
        let (session, _, box) = await Self.dry([TypedLoopTests.button], [.pick("press_escape")])
        await session.replan("press escape")
        #expect(Self.notices(box) == ["Dry run, nothing was sent. 1. Press Escape."])
    }

    @Test func aDryRunStopsWhereAnotherAppWouldOpen() async {
        let (session, _, box) = await Self.dry([TypedLoopTests.button], [.pick("open_app"), .pick("click_element")])
        await session.replan("open safari")
        #expect(Self.notices(box) == ["Dry run, nothing was sent. 1. Open Safari."], "the next step would be decided on the wrong screen")
        #expect(box.events.withLock { $0.contains(.agentCursor(AgentCursorState(.acting, label: "Open Safari"))) })
    }

    @Test func aDryRunStillAsksAndAYesOnlyShowsTheStep() async {
        // Return with no field in focus could press any default button, so the gate asks. A dry run keeps the gate.
        let script: [ScriptedDecider.Choice] = [.pick("press_escape"), .pick("press_enter"), .done]
        let (no, _, refused) = await Self.dry([TypedLoopTests.button], script)
        await no.replan("press escape and then enter")
        #expect(Self.results(refused).map(\.status) == [.acknowledged, .failed])
        #expect(Self.results(refused).last?.detail == ActionRunner.saidNo)
        let (yes, _, approved) = await Self.dry([TypedLoopTests.button], script, answer: .yes)
        await yes.replan("press escape and then enter")
        #expect(Self.notices(approved) == ["Dry run, nothing was sent. 1. Press Escape. 2. Press Return."])
    }
}
