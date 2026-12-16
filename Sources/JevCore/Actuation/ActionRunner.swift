import Foundation

public enum ConfirmationAnswer: String, Codable, Sendable { case yes, no, timedOut }

public struct ConfirmationRequest: Sendable, Equatable {
    public var action: String
    public var findings: [GateFinding]
    public var app: String?
}

/// Asks the user for a Yes. Phase 6 brings the confirmation card (a real Yes button, a 30 s
/// countdown that only denies). Until then the default refuses everything.
public protocol Confirmer: Sendable {
    func confirm(_ request: ConfirmationRequest) async -> ConfirmationAnswer
}

public struct DenyingConfirmer: Confirmer {
    public init() {}
    public func confirm(_ request: ConfirmationRequest) async -> ConfirmationAnswer { .no }
}

/// Turns one gated action into input events, in groups. A group is posted whole: a key down is
/// always followed by its key up and a mouse down by its mouse up, so a takeover can never leave
/// a key or button stuck. Between groups the runner checks for a takeover.
public enum EventPlanner {
    public static let textChunk = 20
    public static let scrollStep = 3

    public struct Plan: Sendable, Equatable {
        public var groups: [[InputEvent]]
        /// The place the agent acts, for the agent cursor.
        public var point: ScreenPoint?
        /// True when the plan moves the user's real pointer (a click goes through the system
        /// event stream at a screen point).
        public var movesPointer: Bool
    }

    public static func plan(_ action: AgentAction, target: Element?, focused: Element?, held: Modifiers) -> Plan? {
        switch action {
        case .click(_, let button):
            guard let t = target else { return nil }
            let p = ScreenPoint(t.frame)
            return Plan(groups: [[.mouseMove(to: p)], [.mouseDown(button, at: p), .mouseUp(button, at: p)]], point: p, movesPointer: true)
        case .type(let text, let id):
            var groups: [[InputEvent]] = []
            var point: ScreenPoint? = nil
            if id != nil {
                guard let t = target else { return nil }
                let p = ScreenPoint(t.frame)
                point = p
                groups = [[.mouseMove(to: p)], [.mouseDown(.left, at: p), .mouseUp(.left, at: p)]]
            }
            groups += chunks(text, textChunk).map { [.text($0)] }
            return Plan(groups: groups, point: point ?? focused.map { ScreenPoint($0.frame) }, movesPointer: id != nil)
        case .key(let combo):
            let m = combo.modifiers.union(held)
            return Plan(groups: [[.keyDown(combo.key, modifiers: m), .keyUp(combo.key, modifiers: m)]],
                        point: focused.map { ScreenPoint($0.frame) }, movesPointer: false)
        case .scroll(let lines, _):
            guard let at = (target ?? focused).map({ ScreenPoint($0.frame) }), lines != 0 else { return nil }
            var groups: [[InputEvent]] = []
            var left = abs(lines)
            while left > 0 { let s = min(scrollStep, left); groups.append([.scroll(lines: lines < 0 ? -s : s, at: at)]); left -= s }
            return Plan(groups: groups, point: at, movesPointer: false)
        case .holdModifiers, .releaseModifiers:
            return Plan(groups: [], point: nil, movesPointer: false)
        }
    }
}

private func chunks(_ s: String, _ size: Int) -> [String] {
    var out: [String] = [], current = ""
    for ch in s { current.append(ch); if current.count >= size { out.append(current); current = "" } }
    if !current.isEmpty { out.append(current) }
    return out
}

/// Runs agent actions one at a time: gate, then a Yes if the gate asks for one, then the
/// interruption check, then the events. Any input from the user cancels every queued action and
/// pauses; the kill switch stops. Neither ever resumes on its own: only `resume()` does.
public actor ActionRunner {
    public struct Step: Sendable, Equatable {
        public var action: AgentAction
        public var modelRiskHigh: Bool
        public init(_ action: AgentAction, modelRiskHigh: Bool = false) { self.action = action; self.modelRiskHigh = modelRiskHigh }
    }

    public enum State: String, Sendable { case ready, running, paused, stopped }

    public enum Outcome: Sendable, Equatable {
        case done
        case refused(String)
        case declined(ConfirmationAnswer)
        case cancelled(String)
        case failed(String)
    }

    /// What happened, in order. The shell shows these; phase 6 writes them to the audit log.
    public enum Note: Sendable, Equatable {
        case gate(action: String, verdict: GateVerdict)
        case asked(action: String, categories: [LockedCategory])
        case answered(action: String, answer: ConfirmationAnswer)
        /// Sent at least `Timing.borrowNoticeMs` before the agent moves the user's real pointer:
        /// which app, why and about how long. The UI shows the borrowing banner.
        case borrowingPointer(app: String, why: String, expectedMs: Int)
        /// The pointer is the user's again (the action finished, failed or was cancelled).
        case borrowEnded
        case posted(action: String, events: Int)
        case tookOver(dropped: Int)
        case stopped(dropped: Int)
        case resumed
    }

    private let sink: any EventSink
    private let elements: any ElementLookup
    private let confirmer: any Confirmer
    private let cursor: (any AgentCursorDisplay)?
    private let now: @Sendable () -> Double
    private let sleep: @Sendable (Int) async -> Void
    private let onNote: (@Sendable (Note) -> Void)?
    public let timing: Timing
    /// Whether a click may move the user's real pointer. Off by default: the 06 spec makes this
    /// "Drive" mode opt-in, and the human has not said otherwise for the new plan.
    public let allowPointer: Bool

    public private(set) var state: State = .ready
    public private(set) var queue: [Step] = []
    public private(set) var held: Modifiers = []
    public private(set) var notes: [Note] = []
    private var killSwitch: KillSwitch
    /// Bumped by every takeover and stop. A step that sees it change stops before its next event.
    private var epoch = 0
    private var lastPoint: ScreenPoint?

    public init(sink: any EventSink, elements: any ElementLookup, confirmer: any Confirmer = DenyingConfirmer(),
                cursor: (any AgentCursorDisplay)? = nil, allowPointer: Bool = false, killSwitch: KillSwitch = KillSwitch(),
                timing: Timing = Timing(), onNote: (@Sendable (Note) -> Void)? = nil,
                now: @escaping @Sendable () -> Double = { Mono.now() },
                sleep: @escaping @Sendable (Int) async -> Void = { ms in try? await Task.sleep(for: .milliseconds(ms)) }) {
        self.sink = sink; self.elements = elements; self.confirmer = confirmer; self.cursor = cursor
        self.allowPointer = allowPointer; self.killSwitch = killSwitch; self.now = now
        self.timing = timing; self.onNote = onNote; self.sleep = sleep
    }

    /// The UI's motion numbers (Darrell's MOTION.md, Pam's review), which the runner keeps by
    /// waiting. All are design numbers and can be tuned.
    public struct Timing: Sendable, Equatable {
        /// Agent cursor travel time for one screen width, scaled by the distance.
        public var travelMsPerScreenWidth = 600
        /// The cursor rests on the target ring at least this long before the action.
        public var restMs = 250
        /// The borrowing notice comes at least this long before a real-pointer event.
        public var borrowNoticeMs = 1000
        public var screenWidth = 1440.0
        public init() {}
        public static let none: Timing = { var t = Timing(); t.travelMsPerScreenWidth = 0; t.restMs = 0; t.borrowNoticeMs = 0; return t }()

        public func travelMs(from a: ScreenPoint?, to b: ScreenPoint) -> Int {
            guard let a, screenWidth > 0 else { return 0 }
            let d = ((a.x - b.x) * (a.x - b.x) + (a.y - b.y) * (a.y - b.y)).squareRoot()
            return Int((Double(travelMsPerScreenWidth) * min(d / screenWidth, 2)).rounded())
        }
    }

    private func note(_ n: Note) { notes.append(n); onNote?(n) }

    // MARK: queue

    /// Adds steps. Refused while paused or stopped: steps decided before a takeover are stale.
    @discardableResult
    public func enqueue(_ steps: [Step]) -> Bool {
        guard state == .ready || state == .running else { return false }
        queue += steps
        return true
    }

    /// Runs queued steps until the queue is empty, or a takeover or stop ends the run.
    public func run() async -> [(Step, Outcome)] {
        guard state == .ready else { return [] }
        var results: [(Step, Outcome)] = []
        while state == .ready || state == .running, !queue.isEmpty {
            state = .running
            let step = queue.removeFirst()
            let outcome = await perform(step)
            results.append((step, outcome))
            if case .failed = outcome { cancelAll(); break }
        }
        if state == .running { state = .ready }
        if state == .ready { await cursor?.show(AgentCursorState(.idle, at: lastPoint)) }
        return results
    }

    private func perform(_ step: Step) async -> Outcome {
        let started = epoch
        let label = step.action.label
        let app = await elements.frontApp()
        let focused = await elements.focusedElement()
        var target: Element? = nil
        if let id = step.action.elementId { target = await elements.element(id: id) }

        // 1. The safety decision.
        let verdict = LockedListGate.judge(GateRequest(action: step.action, heldModifiers: held, target: target,
                                                       focused: focused, app: app, modelRiskHigh: step.modelRiskHigh))
        note(.gate(action: label, verdict: verdict))
        switch verdict {
        case .deny(let why): return .refused(why)
        case .confirm(let findings):
            note(.asked(action: label, categories: findings.map(\.category)))
            let answer = await confirmer.confirm(ConfirmationRequest(action: label, findings: findings, app: app?.name))
            note(.answered(action: label, answer: answer))
            guard answer == .yes else { return .declined(answer) }
        case .allow: break
        }

        // 2. The interruption check runs after the safety decision (Freefall B2): a takeover
        // while the card was open cancels the step even if the answer was Yes.
        guard epoch == started, state == .running else { return .cancelled("you took over before it ran") }

        // The screen may have changed while the card was open: the target must still be the same.
        if let id = step.action.elementId, verdict.needsConfirmation {
            let again = await elements.element(id: id)
            guard epoch == started else { return .cancelled("you took over before it ran") }
            guard let again, let t = target, again.role == t.role, again.text == t.text, again.secure == t.secure else {
                return .refused("element \(id) changed while waiting for your answer")
            }
            target = again
        }

        switch step.action {
        case .holdModifiers(let m): held.formUnion(m); return .done
        case .releaseModifiers(let m): held.subtract(m); return .done
        default: break
        }

        guard let plan = EventPlanner.plan(step.action, target: target, focused: focused, held: held) else {
            return .refused("nothing to act on for \(label)")
        }
        if plan.movesPointer {
            guard allowPointer else { return .refused("moving your pointer is off; turn on Drive mode to allow clicks") }
        }
        let outcome = await act(plan, label: label, app: app, started: started, waitForCursor: plan.movesPointer || step.action.isScroll)
        if plan.movesPointer { note(.borrowEnded) }
        return outcome
    }

    /// Shows the agent cursor, waits for it and for the borrowing notice, then posts the events.
    private func act(_ plan: EventPlanner.Plan, label: String, app: FrontApp?, started: Int, waitForCursor: Bool) async -> Outcome {
        // The cursor travels and rests on the target before the action. A step that does not
        // wait (keys, typing into the focused field) shows the ring at the target at once.
        let to = plan.point ?? lastPoint
        let travel = waitForCursor ? (to.map { timing.travelMs(from: lastPoint, to: $0) } ?? 0) : 0
        var waitMs = waitForCursor ? travel + timing.restMs : 0
        if plan.movesPointer {
            waitMs = max(waitMs, timing.borrowNoticeMs)
            note(.borrowingPointer(app: app?.name ?? "the front app", why: label, expectedMs: waitMs + 100 * plan.groups.count))
        }
        if let to { lastPoint = to }
        await cursor?.show(AgentCursorState(.acting, at: to, travelMs: travel))
        if waitMs > 0 {
            await sleep(waitMs)
            // Moving the mouse while the pointer is borrowed ends the borrowing, like any takeover.
            guard epoch == started else { return .cancelled("you took over before it ran") }
        }

        // 3. The events, a whole group at a time, checking for a takeover before each group.
        var posted = 0
        for group in plan.groups {
            guard epoch == started else {
                if posted > 0 { note(.posted(action: label, events: posted)) }
                return .cancelled("you took over during the action")
            }
            for event in group {
                do { try await sink.post(event); posted += 1 } catch {
                    note(.posted(action: label, events: posted))
                    return .failed("could not send input: \(error)")
                }
            }
        }
        note(.posted(action: label, events: posted))
        // The click ripple plays only once the click has been posted.
        if plan.groups.joined().contains(where: { if case .mouseDown = $0 { return true }; return false }) {
            await cursor?.show(AgentCursorState(.clicked, at: to))
        }
        return .done
    }

    // MARK: interruption

    /// Every input event the monitor sees. Our own tagged events are ignored.
    public func observe(_ o: InputObservation) async {
        guard !o.isOurs else { return }
        if killSwitch.trips(o, at: now()) { await stop(); return }
        if o.isUserTakeover, state == .running || !queue.isEmpty { await takeOver() }
    }

    /// The user moved the mouse or typed: cancel every queued action and pause.
    public func takeOver() async {
        guard state == .ready || state == .running else { return }
        let dropped = cancelAll()
        state = .paused
        note(.tookOver(dropped: dropped))
        await cursor?.show(AgentCursorState(.paused, at: lastPoint))
    }

    /// The kill switch or the Stop button: cancel everything and stop the task.
    public func stop() async {
        let dropped = cancelAll()
        state = .stopped
        note(.stopped(dropped: dropped))
        await cursor?.show(.hidden)
    }

    /// The only way back after a takeover or a stop. Cancelled steps stay cancelled.
    public func resume() async {
        guard state == .paused || state == .stopped else { return }
        state = .ready
        note(.resumed)
        await cursor?.show(AgentCursorState(.idle, at: lastPoint))
    }

    @discardableResult
    private func cancelAll() -> Int {
        epoch += 1
        let n = queue.count
        queue.removeAll()
        held = []
        return n
    }
}
