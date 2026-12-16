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
        /// Sent before the agent moves the user's real pointer: which app, why and about how long.
        case willMovePointer(app: String, why: String, aboutMs: Int)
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
                now: @escaping @Sendable () -> Double = { Mono.now() }) {
        self.sink = sink; self.elements = elements; self.confirmer = confirmer; self.cursor = cursor
        self.allowPointer = allowPointer; self.killSwitch = killSwitch; self.now = now
    }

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
        notes.append(.gate(action: label, verdict: verdict))
        switch verdict {
        case .deny(let why): return .refused(why)
        case .confirm(let findings):
            notes.append(.asked(action: label, categories: findings.map(\.category)))
            let answer = await confirmer.confirm(ConfirmationRequest(action: label, findings: findings, app: app?.name))
            notes.append(.answered(action: label, answer: answer))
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
            notes.append(.willMovePointer(app: app?.name ?? "the front app", why: label, aboutMs: 100 * plan.groups.count))
        }
        if let p = plan.point { lastPoint = p }
        await cursor?.show(AgentCursorState(.acting, at: plan.point ?? lastPoint))

        // 3. The events, a whole group at a time, checking for a takeover before each group.
        var posted = 0
        for group in plan.groups {
            guard epoch == started else {
                if posted > 0 { notes.append(.posted(action: label, events: posted)) }
                return .cancelled("you took over during the action")
            }
            for event in group {
                do { try await sink.post(event); posted += 1 } catch {
                    notes.append(.posted(action: label, events: posted))
                    return .failed("could not send input: \(error)")
                }
            }
        }
        notes.append(.posted(action: label, events: posted))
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
        notes.append(.tookOver(dropped: dropped))
        await cursor?.show(AgentCursorState(.paused, at: lastPoint))
    }

    /// The kill switch or the Stop button: cancel everything and stop the task.
    public func stop() async {
        let dropped = cancelAll()
        state = .stopped
        notes.append(.stopped(dropped: dropped))
        await cursor?.show(.hidden)
    }

    /// The only way back after a takeover or a stop. Cancelled steps stay cancelled.
    public func resume() async {
        guard state == .paused || state == .stopped else { return }
        state = .ready
        notes.append(.resumed)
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
