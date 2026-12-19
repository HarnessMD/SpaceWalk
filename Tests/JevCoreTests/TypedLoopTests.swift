import Foundation
import Synchronization
import Testing
@testable import JevCore

/// A notes app with one button and one field: typing fills the field, the button opens a new note.
final class TypedScreen: Perceiving {
    struct State { var elements: [Element]; var field = ""; var looks = 0; var ran: [String] = []; var risks: [Bool] = []; var spans: [Range<Int>?] = []; var dead = false
        /// The app in front, and whether Notes can still be read when it is behind.
        var front = TypedScreen.notes; var quit = false }
    static let notes = AppIdentity(name: "Notes", bundleId: "com.apple.Notes", pid: 1), mail = AppIdentity(name: "Mail", bundleId: "com.apple.mail", pid: 2)
    let state: Mutex<State>
    init(_ elements: [Element]) { state = Mutex(State(elements: elements)) }
    func invalidate() async {}
    func observe() async -> Observation { await observe(app: nil) }
    /// Both apps show the same list, so only the app tells them apart.
    func observe(app pinned: AppIdentity?) async -> Observation {
        state.withLock { s in
            s.looks += 1
            let app = pinned ?? s.front
            if s.quit, app == Self.notes { return .unavailable(app) }
            return Observation(snapshotId: "s\(s.looks)", takenAt: Double(s.looks), app: app,
                               focusedField: s.field.isEmpty ? nil : FocusedField(role: "textbox", valuePreview: s.field), elements: s.elements, truncated: false, tookMs: Double(s.looks))
        }
    }
    func run(_ c: Candidate, _ span: Range<Int>?, _ risk: Bool, status: DispatchStatus = .acknowledged, detail: String = "Done.") -> ExecutionOutcome {
        state.withLock { s in
            s.ran.append(c.summary); s.risks.append(risk); s.spans.append(span)
            if status == .acknowledged, !s.dead {
                switch c.action {
                case .typeText(let text, _): s.field = text
                case .clickElement: s.elements.append(StepCandidatesTests.element("e09", "Body", role: "textbox", editable: true))
                default: break
                }
            }
        }
        return ExecutionOutcome(result: ActionResult(dispatchId: "", status: status, detail: detail, tookMs: 0),
                                verification: Verification(dispatchId: "", expected: "", observed: "", outcome: .unknown, evidence: .none, nextStep: "observe"))
    }
}

/// Answers each step with the next scripted choice; the last one repeats.
final class ScriptedDecider: Decider {
    enum Choice { case pick(String, span: String? = nil, risk: RiskLevel = .low), wait, vision, done, notForMe, made(String), fail }
    let name = "script", capabilities = DeciderCapabilities(nativeMultiQuestion: true, acceptsImages: false, hosted: false)
    let left: Mutex<[Choice]>, onDecide: @Sendable () async -> Void
    init(_ choices: [Choice], onDecide: @escaping @Sendable () async -> Void = {}) { left = Mutex(choices); self.onDecide = onDecide }
    func decide(_ b: DecisionBatch) async throws -> StepDecisions {
        await onDecide()
        let choice = left.withLock { $0.count > 1 ? $0.removeFirst() : $0[0] }
        var d = StepDecisions(snapshotId: b.snapshotId, intentEpoch: b.intentEpoch, forMe: BoolDecision(value: true, p: 1), requestComplete: BoolDecision(value: true, p: 1),
                              action: .wait, actionP: 1, risk: RiskDecision(level: .low, score: 0), taskDone: BoolDecision(value: false, p: 0), backend: name, latencyMs: 0)
        switch choice {
        case .pick(let kind, let span, let risk):
            d.action = b.candidates.first { $0.action.kind == kind }.map { .candidate(id: $0.id) } ?? .wait
            d.textSpan = span; d.risk = RiskDecision(level: risk, score: 1)
        case .wait: break
        case .vision: d.action = .askVision
        case .done: d.action = .done
        case .notForMe: d.forMe = BoolDecision(value: false, p: 0)
        case .made(let id): d.action = .candidate(id: id)
        case .fail: throw DeciderError.timedOut(afterMs: 1)
        }
        return d
    }
}

extension TypedScreen: FinderResolving {
    func hasFolder(_ name: String) async -> Bool { name == "applications" }
}

struct TypedLoopTests {
    @Test func aFinderPlaceRunsLocallyOnce() async {
        let screen = TypedScreen([])
        let script = ScriptedDecider([.fail]) { Issue.record("Unexpected model call") }
        let loop = TypedLoop(perception: screen, decider: EverydayDecider(inner: script)) { pick in
            #expect(pick.candidate.action == .openFolder(name: "applications"))
            var result = screen.run(pick.candidate, pick.span, pick.riskHigh)
            result.verification.outcome = .verified
            return result
        }
        #expect(await loop.start("Could you please open the Applications folder in Finder for me?") == .done)
        #expect(screen.state.withLock { $0.ran.count } == 1)
    }

    static let button = StepCandidatesTests.element("e01", "New Note")
    static let field = StepCandidatesTests.element("e02", "Title", role: "textbox", editable: true)
    private static func loop(_ screen: TypedScreen, _ script: ScriptedDecider, steps: Int = 12) -> TypedLoop {
        var limits = TypedLoop.Limits()
        limits.settleMs = 0; limits.waitMs = 0; limits.steps = steps
        return TypedLoop(perception: screen, decider: script, limits: limits) { screen.run($0.candidate, $0.span, $0.riskHigh) }
    }

    @Test func aTypedRequestRunsToItsEnd() async {
        let screen = TypedScreen([Self.button]), words = "make a new note and type buy olive oil"
        let span = Spans.extract(from: "type buy olive oil").payload.first!
        let end = await Self.loop(screen, ScriptedDecider([.pick("click_element"), .pick("type_text", span: span.text, risk: .high), .done])).start(words)
        #expect(end == .done)
        screen.state.withLock { s in
            #expect(s.ran.count == 2 && s.field == span.text)
            #expect(s.risks == [false, true], "a high risk reaches the gate")
            #expect(s.spans == [nil, span.range], "typed text carries its place in the active clause")
        }
    }

    @Test func doneIsNotBelievedWhenNothingChanged() async {
        #expect(await Self.loop(TypedScreen([Self.button]), ScriptedDecider([.done])).start("make a note") == .unchanged)
        let dead = TypedScreen([Self.button]); dead.state.withLock { $0.dead = true }
        #expect(await Self.loop(dead, ScriptedDecider([.pick("click_element"), .done])).start("new note") == .unchanged)
    }

    @Test func theSameActionOnTheSameScreenIsNotRepeated() async {
        let screen = TypedScreen([Self.button]); screen.state.withLock { $0.dead = true }
        #expect(await Self.loop(screen, ScriptedDecider([.pick("click_element")])).start("new note") == .stuck)
        #expect(screen.state.withLock { $0.ran.count } == 1)
    }

    @Test func aFailedOrDeclinedStepEndsTheRequest() async {
        let screen = TypedScreen([Self.button])
        let loop = TypedLoop(perception: screen, decider: ScriptedDecider([.pick("click_element")])) { screen.run($0.candidate, $0.span, $0.riskHigh, status: .failed, detail: "You said no.") }
        #expect(await loop.start("new note") == .failed("You said no."))
        #expect(screen.state.withLock { $0.ran.count } == 1)
    }

    @Test func nothingRunsOnAnAnswerThatIsNotFromTheList() async {
        for choice in [ScriptedDecider.Choice.made("c99"), .pick("click_element", span: "rm -rf"), .fail, .vision, .notForMe, .wait] {
            let screen = TypedScreen([Self.button, Self.field])
            let end = await Self.loop(screen, ScriptedDecider([choice])).start("type hello")
            #expect(end != .done && screen.state.withLock { $0.ran.isEmpty })
        }
    }

    @Test func anAppThatCannotBeReadEndsTheRequestUndecided() async {
        // Pinned to Notes after the first step; then Notes is gone.
        let screen = TypedScreen([Self.button]), looks = Mutex(0), asked = Mutex(0)
        let decider = ScriptedDecider([.pick("click_element"), .wait, .done]) { asked.withLock { $0 += 1 } }
        var limits = TypedLoop.Limits(); limits.settleMs = 0; limits.waitMs = 0
        let loop = TypedLoop(perception: screen, decider: decider, limits: limits, app: {
            let n = looks.withLock { $0 += 1; return $0 }
            if n == 3 { screen.state.withLock { $0.quit = true } }
            return n == 1 ? nil : TypedScreen.notes
        }) { screen.run($0.candidate, $0.span, $0.riskHigh) }
        let end = await loop.start("new note")
        #expect(end == .unreadable(app: "Notes"))
        #expect(asked.withLock { $0 } == 2, "the empty look never reaches the decider")
        #expect(screen.state.withLock { $0.ran.count } == 1)
        #expect(TypedSession.sentence(for: end) == "I can't read Notes right now, so I stopped.")
    }

    @Test func itStopsAfterTooManySteps() async {
        let screen = TypedScreen([Self.button])
        #expect(await Self.loop(screen, ScriptedDecider([.pick("scroll_down")]), steps: 4).start("scroll down until the end") == .tooManySteps)
        #expect(screen.state.withLock { $0.ran.count } == 4)
    }

    @Test func stopWhileDecidingRunsNothing() async {
        let screen = TypedScreen([Self.button]), box = Mutex<TypedLoop?>(nil)
        let loop = Self.loop(screen, ScriptedDecider([.pick("click_element")]) { await box.withLock { $0 }?.stop() })
        box.withLock { $0 = loop }
        #expect(await loop.start("new note") == .cancelled)
        #expect(screen.state.withLock { $0.ran.isEmpty })
    }

    @Test func resumeRunsTheSameWordsAgain() async {
        let screen = TypedScreen([Self.button]), loop = Self.loop(screen, ScriptedDecider([.pick("click_element"), .done, .pick("click_element"), .done]))
        #expect(await loop.resume() == .cancelled, "nothing to resume")
        #expect(await loop.start("new note") == .done)
        #expect(await loop.resume() == .done)
        #expect(screen.state.withLock { $0.ran.count } == 2)
    }
}
