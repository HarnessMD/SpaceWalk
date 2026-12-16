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
}
