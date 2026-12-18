import Foundation

/// Holds the first answer to one confirmation and drops every later one (a late card tap
/// after the deadline, or a second tap).
private final class AnswerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: ConfirmationAnswer?
    private var waiter: CheckedContinuation<ConfirmationAnswer, Never>?
    func resolve(_ a: ConfirmationAnswer) {
        lock.lock()
        guard value == nil else { lock.unlock(); return }
        value = a
        let w = waiter; waiter = nil
        lock.unlock()
        w?.resume(returning: a)
    }
    func wait() async -> ConfirmationAnswer {
        await withCheckedContinuation { c in
            lock.lock()
            if let v = value { lock.unlock(); c.resume(returning: v) } else { waiter = c; lock.unlock() }
        }
    }
}

private func chunks(_ s: String, _ size: Int) -> [String] {
    var out: [String] = [], current = ""
    for ch in s { current.append(ch); if current.count >= size { out.append(current); current = "" } }
    if !current.isEmpty { out.append(current) }
    return out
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

    /// - Parameters:
    ///   - lastPoint: where the agent last acted; keys and focused-field typing show the ring
    ///     there, and a scroll with no element scrolls there.
    ///   - usePointer: false (the default) clicks in the background with `press`, which never
    ///     touches the user's pointer. True plans the real-pointer click, Drive mode's fallback.
    public static func plan(_ action: AgentAction, target: Element?, lastPoint: ScreenPoint?, held: Modifiers, focused: FocusedField? = nil, usePointer: Bool = false) -> Plan? {
        func click(_ id: String, _ button: MouseButton, _ p: ScreenPoint) -> [[InputEvent]] {
            usePointer ? [[.mouseMove(to: p)], [.mouseDown(button, at: p, on: id), .mouseUp(button, at: p)]]
                       : [[.press(elementId: id, at: p)]]
        }
        switch action {
        case .click(let id, let button):
            guard let t = target, button == .left || usePointer else { return nil }
            let p = ScreenPoint(t.frame)
            return Plan(groups: click(id, button, p), point: p, movesPointer: usePointer)
        case .type(let text, let id):
            var groups: [[InputEvent]] = []
            var point = lastPoint
            if let id {
                guard let t = target else { return nil }
                let p = ScreenPoint(t.frame)
                point = p
                groups = click(id, .left, p)
            }
            if target.map(LockedListGate.isSearch) ?? LockedListGate.isSearch(focused) {
                groups.append([.keyDown(.character("a"), modifiers: .command), .keyUp(.character("a"), modifiers: .command)])
            }
            groups += chunks(text, textChunk).map { [.text($0)] }
            return Plan(groups: groups, point: point, movesPointer: usePointer && id != nil)
        case .key(let combo):
            let m = combo.modifiers.union(held)
            return Plan(groups: [[.keyDown(combo.key, modifiers: m), .keyUp(combo.key, modifiers: m)]], point: lastPoint, movesPointer: false)
        case .scroll(let lines, _):
            guard let at = target.map({ ScreenPoint($0.frame) }) ?? lastPoint, lines != 0 else { return nil }
            var groups: [[InputEvent]] = []
            var left = abs(lines)
            while left > 0 { let s = min(scrollStep, left); groups.append([.scroll(lines: lines < 0 ? -s : s, at: at)]); left -= s }
            return Plan(groups: groups, point: at, movesPointer: false)
        case .holdModifiers, .releaseModifiers, .delegate:
            return Plan(groups: [], point: nil, movesPointer: false)
        }
    }
}

/// Runs agent actions one at a time: gate, then a Yes if the gate asks for one, then the
/// interruption check, then the events. Any input from the user cancels every queued action and
/// pauses; the kill switch stops. Neither ever resumes on its own: only `resume()` does.
///
/// Seams (docs/SEAMS.md): it reads the screen through `Perceiving`, tells the UI everything
/// through `SessionEvent`, and is reached from the session through `GatedExecutor: Executing`.
public actor ActionRunner {
    public struct Step: Sendable, Equatable {
        public var action: AgentAction
        public var modelRiskHigh: Bool
        /// The decision model was not confident in this step: it asks first.
        public var modelUnsure: Bool
        /// The candidate this step was built from, when it came through `Executing`.
        public var origin: Candidate?
        /// For typed text: `SpanCandidate.range` of the words in the transcript. A typed step
        /// that needs a Yes and has no span is refused: its text is not the user's words.
        public var span: Range<Int>?
        /// The target element as it was when the step was decided, and the look it was in. Element ids are
        /// per-walk indices, so the fresh look finds it again by what it is (`ElementTracker.find`).
        public var decided: Element?
        public var decidedOn: Observation?
        /// The app the step was decided in. It never runs in another one: a key has no element to check.
        public var app: AppIdentity?
        public init(_ action: AgentAction, modelRiskHigh: Bool = false, modelUnsure: Bool = false, origin: Candidate? = nil, span: Range<Int>? = nil,
                    decided: Element? = nil, app: AppIdentity? = nil) {
            self.action = action; self.modelRiskHigh = modelRiskHigh; self.modelUnsure = modelUnsure; self.origin = origin; self.span = span
            self.decided = decided; self.app = app
        }
    }

    public enum State: String, Sendable { case ready, running, paused, stopped }

    public enum Outcome: Sendable, Equatable {
        case done
        /// The inner executor ran a delegated candidate; its own outcome, verification included.
        case delegated(ExecutionOutcome)
        case refused(String)
        case declined(ConfirmationAnswer)
        case cancelled(String)
        case failed(String)
    }

    /// The runner's own log, in order. Phase 6 writes it to the audit log. Not a seam: the UI
    /// hears about all of it through `SessionEvent`.
    public enum Note: Sendable, Equatable {
        case gate(action: String, verdict: GateVerdict)
        case asked(action: String, categories: [LockedCategory])
        case answered(action: String, answer: ConfirmationAnswer)
        case borrowingPointer(app: String, why: String, expectedMs: Int)
        case borrowEnded
        case posted(action: String, events: Int)
        case tookOver(dropped: Int)
        case stopped(dropped: Int)
        case resumed
        /// What went wrong inside, for the log only: the panel gets a plain sentence (Pam).
        case failed(action: String, detail: String)
    }

    /// The UI's motion numbers (Darrell's MOTION.md, Pam's review), which the runner keeps by
    /// waiting. All are design numbers and can be tuned.
    public struct Timing: Sendable, Equatable {
        /// Agent cursor travel time for one screen width, scaled by the distance.
        public var travelMsPerScreenWidth = 600
        /// The cursor rests on the target ring at least this long before the action.
        public var restMs = 250
        /// The most an ordinary step waits, travel included. A harmless one does not wait, and one that needed a
        /// Yes keeps the whole travel and rest. The user's choice (SWL-43): the wait is also their moment to press Esc.
        public var ordinaryMs = 150
        /// The borrowing notice comes at least this long before a real-pointer event.
        public var borrowNoticeMs = 1000
        /// The confirmation deadline. The runner owns it: no answer by then is `timedOut`.
        public var confirmTimeoutMs = 30_000
        public var screenWidth = 1440.0
        public init() {}

        public func travelMs(from a: ScreenPoint?, to b: ScreenPoint) -> Int {
            guard let a, screenWidth > 0 else { return 0 }
            let d = ((a.x - b.x) * (a.x - b.x) + (a.y - b.y) * (a.y - b.y)).squareRoot()
            return Int((Double(travelMsPerScreenWidth) * min(d / screenWidth, 2)).rounded())
        }

        /// How long the cursor travels, and how long the action waits for it.
        func wait(_ pace: Pace, from a: ScreenPoint?, to b: ScreenPoint?) -> (travel: Int, total: Int) {
            let travel = b.map { travelMs(from: a, to: $0) } ?? 0
            switch pace {
            case .atOnce: return (0, 0)
            case .ordinary: return (min(travel, ordinaryMs), min(travel + restMs, ordinaryMs))
            case .full: return (travel, travel + restMs)
            }
        }
    }

    private let sink: any EventSink
    private let perception: any Perceiving
    private let confirmer: any Confirmer
    private let inner: (any Executing)?
    private let onEvent: @Sendable (SessionEvent) -> Void
    private let now: @Sendable () -> Double
    private let sleep: @Sendable (Int) async -> Void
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
    /// The question on the card now. A stop or a takeover answers it No at once, so the card
    /// goes with the task instead of waiting out its deadline (#82 follow-up).
    private var openQuestion: AnswerBox?
    /// What bumped `epoch` last, for the sentence when a step decided before it is refused.
    private var lastCut: Cut?
    private enum Cut { case stop, takeover, failure }
    /// Requests in progress (`taskStarted` minus `taskEnded`). While one is open the user's input
    /// counts as a takeover even with nothing queued: the loop may be deciding (Kevin, issue #57).
    private var openTasks = 0
    private var lastPoint: ScreenPoint?
    /// Why a step was cut off: Stop (or the kill switch) or the user's own input.
    private var cutBefore: String { state == .stopped ? Self.stoppedBefore : Self.tookOverBefore }
    private var cutDuring: String { state == .stopped ? Self.stoppedDuring : Self.tookOverDuring }
    /// False after a cursor state with no position, until one with a position.
    private var cursorShown = true
    /// The last `taskScope` sent, so it is sent on changes only.
    private var scopeSent: (app: String, visibility: WindowVisibility)?
    /// The last step left the cursor `.showing` a target (the Drive-off offer).
    private var showing = false
    /// The frame the showing mark points at: a click there by the user clears the mark.
    private var showingFrame: Frame?
    /// The app the agent is acting in, from the latest observation: background-mode takeovers
    /// count only for input that goes to it.
    private var targetApp: Int32?
    /// True from the borrowing notice until the real-pointer events are done (Drive mode).
    private var pointerBorrowed = false
    /// When the user last moved the mouse. It is borrowed only once it has rested this long.
    private var mouseMovedAt: Double = -.infinity
    private static let mouseRestS = 0.5
    /// SpaceWalk's own process: input that goes to its panel (the next instruction, Stop,
    /// Resume) or its confirmation card is not a takeover, unless the pointer is borrowed at that
    /// moment. Any overlay of ours that sits over a target must ignore mouse events (as the
    /// cursor overlay does), or the user's clicks on the target would land in our pid and stop
    /// counting.
    private let ownPid: Int32?
    /// A delegated step (open an app) brings its app to the front itself: activations until
    /// this time are ours, not the user's.
    private var ownActivationUntil: Double = -.infinity
    /// The task's app, pinned at its first step (Pam's guard). Background mode lets the user
    /// click into other apps, but observation and keys follow the front app, so a step must
    /// never act in an app it was not decided for. Moves only when SpaceWalk itself opened or
    /// activated an app (a delegated step); cleared by `beginTask()`, `resume()` and `stop()`.
    public private(set) var pinnedApp: AppIdentity?
    /// After a step that opens an app: the app the pin may move to at the next step. Any other
    /// app in front then is the user's doing, and a takeover.
    private var repinTo: (@Sendable (AppIdentity) -> Bool)?

    /// A new user request starts: the next step pins whatever app it finds in front.
    public func beginTask() { pinnedApp = nil; repinTo = nil; scopeSent = nil }

    /// The app the task acts in, for the loop's looks (Jim, with #63's `observe(app:)`). Nil
    /// before the first step pins one, and while an app SpaceWalk opened is waiting to be pinned:
    /// the loop then reads the app in front.
    public var taskApp: AppIdentity? { repinTo == nil ? pinnedApp : nil }

    /// A look at the screen for a step. Background mode reads the task's app even when another
    /// app is in front; Drive mode reads the front app, as it needs the task's app there.
    private func look(_ app: AppIdentity?) async -> Observation {
        allowPointer ? await perception.observe() : await perception.observe(app: app)
    }
    public static let ownActivationGrace = 1.0

    /// - Parameters:
    ///   - inner: runs `.delegate` steps (open an app, a menu command) after they pass the gate.
    ///   - onEvent: the UI seam: agent cursor, pointer borrowing, confirmation, cancellations.
    public init(sink: any EventSink, perception: any Perceiving, confirmer: any Confirmer = DenyingConfirmer(),
                inner: (any Executing)? = nil, allowPointer: Bool = false, ownPid: Int32? = nil, killSwitch: KillSwitch = KillSwitch(),
                timing: Timing = Timing(), onEvent: @escaping @Sendable (SessionEvent) -> Void = { _ in },
                now: @escaping @Sendable () -> Double = { Mono.now() },
                sleep: @escaping @Sendable (Int) async -> Void = { ms in try? await Task.sleep(for: .milliseconds(ms)) }) {
        self.sink = sink; self.perception = perception; self.confirmer = confirmer; self.inner = inner
        self.allowPointer = allowPointer; self.ownPid = ownPid; self.killSwitch = killSwitch; self.timing = timing
        self.onEvent = onEvent; self.now = now; self.sleep = sleep
    }

    private func note(_ n: Note) { notes.append(n) }
    private func cursor(_ s: AgentCursorState) {
        // Whether the cursor is drawn now: a state with no position (a covered target) hides it.
        if s.phase != .idle, s.phase != .hidden { cursorShown = s.position != nil }
        onEvent(.agentCursor(s))
    }

    // MARK: queue

    /// Changes with every takeover, stop and failed step. Read it before deciding and hand it to
    /// `enqueue`: a step decided before a stop is then refused even if the user has resumed since.
    public var mark: Int { epoch }

    /// A request starts. Until `taskEnded`, the user's input is judged by the takeover rule even
    /// while the loop is still deciding, so a step decided meanwhile is refused (its mark is out of
    /// date). The app in front now is the one the user means, unless a step has pinned one already.
    public func taskStarted() async {
        openTasks += 1
        guard pinnedApp == nil else { return }
        targetApp = nil   // unknown until read: any click, key or scroll counts meanwhile
        let pid = await perception.frontPid()
        if pinnedApp == nil { targetApp = pid }
    }

    /// The request has ended: done, failed, stopped or replaced by a fresh one.
    public func taskEnded() { openTasks = max(0, openTasks - 1) }

    /// Why `enqueue` refused steps: paused, stopped, or decided before a takeover or stop that the
    /// user has resumed from since.
    public var refusal: String {
        if state == .paused { return Self.isPaused }
        if state == .stopped { return Self.wasStopped }
        switch lastCut {
        case .stop: return Self.stoppedBefore
        case .takeover: return Self.tookOverBefore
        case .failure, nil: return Self.couldNotFinish
        }
    }

    /// Adds steps. Refused while paused or stopped, and when `mark` is out of date: steps decided
    /// before a takeover are stale.
    @discardableResult
    public func enqueue(_ steps: [Step], since mark: Int? = nil) -> Bool {
        guard state == .ready || state == .running, mark == nil || mark == epoch else { return false }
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
            switch outcome {
            case .failed: cancelAll(); lastCut = .failure
            case .declined, .refused:
                // "Press Enter 3 times": after a No, the candidate's other steps do not ask again.
                if let id = step.origin?.id { queue.removeAll { $0.origin?.id == id } }
            default: break
            }
            if case .failed = outcome { break }
        }
        if state == .running { state = .ready }
        // A Drive-off offer leaves the cursor showing the target; otherwise it goes idle.
        if state == .ready, !showing { cursor(AgentCursorState(.idle, at: lastPoint)) }
        return results
    }

    /// How long an action aimed at an element waits for the agent cursor.
    enum Pace { case atOnce, ordinary, full }

    /// Harmless means it only scrolls, or puts the cursor in a text field, and the gate had nothing to ask.
    static func pace(_ action: AgentAction, target: Element?, verdict: GateVerdict) -> Pace {
        guard verdict == .allow else { return .full }
        switch action {
        case .scroll: return .atOnce
        case .click(_, .left) where target?.editable == true: return .atOnce
        case .delegate(let c): if case .scroll = c.action { return .atOnce } else { return .ordinary }
        default: return .ordinary
        }
    }

    private func perform(_ step: Step) async -> Outcome {
        var step = step
        let started = epoch
        showing = false
        let label = step.action.label
        // Nothing pinned yet: the app the step was decided in. While a repin waits: the app in front.
        // The gate judges the screen as it is now, never the cached look the step was decided on.
        if !step.action.leavesTheAppInFrontAlone {
            // Frames come at most a few times a second, so a name read from one can be from before the last step.
            if step.decided?.fromPixels == true { await perception.rereadText() }
            await perception.invalidate()
        }
        var observation = await look(repinTo == nil ? pinnedApp ?? step.app : nil)
        // 0. The step must act in the task's app, on the element it was decided for.
        if let expected = repinTo {
            repinTo = nil
            if expected(observation.app) {
                pinnedApp = observation.app; scope(.front)
            } else if !allowPointer, let pin = pinnedApp {
                observation = await perception.observe(app: pin)   // not the app SpaceWalk opened: stay in the task's
            }
        }
        // The user may have moved to another app while the first step was being decided.
        if pinnedApp == nil, !observation.unavailable { pinnedApp = step.app ?? observation.app; scope(.front) }
        // Background mode: the task's app could not be read (quit, or this perception sees only
        // the app in front). Refused, never acted on in another app.
        if !allowPointer, observation.unavailable || (pinnedApp.map { $0.pid != observation.app.pid } ?? false) {
            scope(.unknown)
            return .refused(Self.cantRead(pinnedApp?.name ?? observation.app.name))
        }
        // The same element under the id this look gave it. Not found, or not for certain: refused below.
        let target = step.action.elementId.flatMap { id in
            step.decided.map { ElementTracker.find($0, from: step.decidedOn?.elements ?? [], in: observation.elements, texts: (step.decidedOn?.texts ?? [], observation.texts)) } ?? observation.element(id: id)
        }
        if let target { step.action = step.action.retargeted(to: target.id) }
        let plain = Self.plainLabel(step.action, target: target, focused: observation.focusedField)
        if let pin = pinnedApp, pin.pid != observation.app.pid {
            scope(.covered)   // another app is in front of the task's app
            let notice = "You switched to \(observation.app.name), so SpaceWalk stopped working in \(pin.name)."
            takeOver(reason: notice, taskAppInFront: false)
            return .cancelled(notice)
        }
        if let decidedIn = step.app, !observation.app.isSame(as: decidedIn) { return .refused(Self.screenChanged(plain)) }
        targetApp = observation.app.pid
        if let d = step.decided {
            let gone = Self.screenChanged(Self.plainLabel(step.action, target: d, focused: observation.focusedField))
            guard let t = target else { return .refused(gone) }
            // Asked every time, so the log shows how often an app fails it.
            let same = await perception.isSame(d.id, in: step.decidedOn?.snapshotId ?? "", as: t.id, in: observation.snapshotId)
            if t.isRecognisedText {
                // No reference tells this text from another like it, so it must be the only one, in both looks.
                guard let before = step.decidedOn, Self.isOnlyOne(d, in: before), Self.isOnlyOne(t, in: observation) else { return .refused(gone) }
            } else if !same, ElementTracker.couldBeAnotherRow(d, in: step.decidedOn?.elements ?? [], texts: step.decidedOn?.texts ?? [])
                || ElementTracker.couldBeAnotherRow(t, in: observation.elements, texts: observation.texts) { return .refused(gone) }
        }

        // Text that was only recognised has no control to judge, so what is under it is looked at too.
        var under: String?, needsPointer = false
        if let t = target, t.isRecognisedText {
            switch await spot(t, on: observation) {
            case .refused(let why): return .refused(why)
            case .clear(let label, let takesClicks): under = label; needsPointer = !takesClicks
            }
        }

        // 1. The safety decision, on the fresh screen.
        let verdict = LockedListGate.judge(Self.gateRequest(step, held: held, target: target, on: observation, under: under))
        note(.gate(action: label, verdict: verdict))
        var fresh = observation, approved = Set<LockedCategory>()
        switch verdict {
        case .deny(let why): return .refused(why)
        case .confirm(let findings):
            if let speech = SpeechTiming.current {
                guard await speech.waitIfNeeded(), epoch == started, state == .running else {
                    return .cancelled("The request was interrupted.")
                }
            }
            // Typed text must be the user's own words, with the span the card underlines.
            guard let origin = Self.origin(step, app: observation.app.name) else { return .refused(Self.notYourWords) }
            note(.asked(action: label, categories: findings.map(\.category)))
            let request = ConfirmationRequest(category: findings[0].category,
                                              reason: findings.map(\.why).joined(separator: "; "),
                                              preview: Self.preview(step, target: target, held: held),
                                              origin: origin, issuedAt: now(), app: observation.app.name,
                                              actionKind: Self.actionKind(step.action),
                                              mayMovePointer: needsPointer)
            onEvent(.pendingConfirmation(step.origin))
            let answer = await ask(request)
            onEvent(.pendingConfirmation(nil))
            note(.answered(action: label, answer: answer))
            // Cut while the card was up (a stop or takeover also answers it No): say so, not "declined".
            guard epoch == started else { return .cancelled(cutBefore) }
            guard answer == .yes else { return .declined(answer) }
            // The screen may have changed while the card was open: the target must still be the same.
            if target?.fromPixels == true { await perception.rereadText() }
            await perception.invalidate()
            fresh = await look(taskApp)
            if fresh.unavailable { return epoch == started ? .refused(Self.cantRead(observation.app.name)) : .cancelled(cutBefore) }
            if step.action.elementId != nil {
                // The Yes was for that very thing, not for another one like it.
                guard let t = target, let again = ElementTracker.find(t, from: observation.elements, in: fresh.elements, texts: (observation.texts, fresh.texts)),
                      await isStill(t, in: observation, again, in: fresh) else {
                    return epoch == started ? .refused(Self.screenChanged(plain))
                                            : .cancelled(cutBefore)
                }
                step.action = step.action.retargeted(to: again.id)
            }
            // The Yes answered one request. Judge again on the fresh screen: anything the
            // person did not see on the card (another app, a new reason) is not approved.
            approved = Set(findings.map(\.category))
            switch LockedListGate.judge(Self.gateRequest(step, held: held, target: fresh.element(id: step.action.elementId ?? ""), on: fresh, under: under)) {
            case .deny(let why): return .refused(why)
            case .confirm(let now) where !Set(now.map(\.category)).isSubset(of: approved):
                return epoch == started ? .refused(Self.changedWhileAnswering)
                                        : .cancelled(cutBefore)
            default: break
            }
        case .allow: break
        }

        // 2. The interruption check runs after the safety decision (Freefall B2): a takeover
        // while the card was open cancels the step even if the answer was Yes.
        guard epoch == started, state == .running else { return .cancelled(cutBefore) }

        switch step.action {
        case .holdModifiers(let m): held.formUnion(m); return .done
        case .releaseModifiers(let m): held.subtract(m); return .done
        case .delegate(let c):
            guard let inner else {
                note(.failed(action: label, detail: "no executor"))
                return .refused(Self.internalFault)
            }
            // A delegated step aimed at an element waits for the cursor too, unless it only scrolls.
            if let t = c.targetElementId.flatMap({ fresh.element(id: $0) }) {
                let to = ScreenPoint(t.frame)
                let wait = timing.wait(Self.pace(step.action, target: t, verdict: verdict), from: lastPoint, to: to)
                lastPoint = to
                cursor(AgentCursorState(.acting, at: to, travelMs: wait.travel, label: plain))
                if wait.total > 0 { await sleep(wait.total) }
                guard epoch == started else { return .cancelled(cutBefore) }
            } else {
                // Nothing to point at (opening an app, a menu command): the panel and the notch still name the step.
                cursor(AgentCursorState(.acting, label: plain))
            }
            guard HostedStep.current?.allowsStart() != false else { return .refused("The step took too long.") }
            guard SpeechTiming.current?.claim() != false else { return .cancelled("You kept speaking.") }
            ownActivationUntil = .infinity
            HostedStep.current?.started(at: Mono.now())
            let out = await inner.execute(c, observation: fresh)
            ownActivationUntil = now() + Self.ownActivationGrace
            // SpaceWalk itself opened an app: the pin may follow it, and only to that app.
            repinTo = Self.openedApp(by: c.action)
            return .delegated(out)
        default: break
        }

        let target2 = step.action.elementId.flatMap { fresh.element(id: $0) }
        if let t = target2, t.isRecognisedText {
            return await clickText(step, t, on: fresh, approved: approved, pointerOnly: needsPointer, label: label, plain: plain, started: started)
        }
        let typing: Bool = { if case .type = step.action { return true }; return false }()
        // Keys, and text for the focused field, are not aimed at anything.
        let pace = step.action.elementId == nil ? Pace.atOnce : Self.pace(step.action, target: target2, verdict: verdict)
        // First in the background: the user's pointer is never touched.
        if let plan = EventPlanner.plan(step.action, target: target2, lastPoint: lastPoint, held: held, focused: fresh.focusedField) {
            switch await act(plan, label: label, plain: plain, target: target2, app: observation.app.name, started: started, pace: pace, typing: typing) {
            case .outcome(let o): return o
            case .needsPointer: break
            }
        }
        // The background click was not possible. Only Drive mode may borrow the real pointer.
        guard let plan = EventPlanner.plan(step.action, target: target2, lastPoint: lastPoint, held: held, focused: fresh.focusedField, usePointer: true),
              plan.movesPointer else {
            note(.failed(action: label, detail: "no plan for the target"))
            return .refused(Self.notFound)
        }
        guard allowPointer else {
            // The target app is behind another window: pointing at it would point at the
            // front app. Say so instead, and show nothing (Pam, Kevin).
            if case .covered = await checkPoints(plan) {
                scope(.covered, force: true)   // the outline changes before the sentence shows (Kevin)
                return .refused(Self.covered(target2, app: observation.app.name))
            }
            // Design 01 C, "Look here": the cursor stays on the target and nothing is posted.
            cursor(AgentCursorState(.showing, at: plan.point, label: plain))
            showing = true
            showingFrame = target2?.frame
            return .refused(Self.needsDrive)
        }
        let result = await act(plan, label: label, plain: plain, target: target2, app: observation.app.name, started: started, pace: .full, typing: typing)
        // The banner ends only if it was shown: a step refused before the borrowing notice
        // (a covered target) sends no borrow events at all.
        if pointerBorrowed {
            pointerBorrowed = false
            note(.borrowEnded)
            onEvent(.pointerBorrow(nil))
        }
        if case .outcome(let o) = result { return o }
        note(.failed(action: label, detail: "the pointer click was not sent"))
        return .failed(Self.couldNotFinish)
    }

    private enum Spot { case clear(label: String, takesClicks: Bool), refused(String) }

    /// What is under recognised text: it must be the same app's window, with nothing else to press.
    private func spot(_ t: Element, on o: Observation) async -> Spot {
        switch await perception.under(ScreenPoint(t.frame), in: o.app) {
        // Such a control is never offered by its own name either.
        case .nothingToPress(let label, _) where Config.isDenied(text: label): .refused(Self.wrongPoint("that spot is something I never click"))
        case .nothingToPress(let label, let takesClicks): .clear(label: label, takesClicks: takesClicks)
        case .control: .refused(Self.wrongPoint("the click would land on something else"))
        case .otherWindow: .refused(Self.covered(t, app: o.app.name))
        case .unreadable: .refused(Self.wrongPoint("I can't tell what's under that spot"))
        }
    }

    /// The cursor stays on the target for the user to click, as when Drive mode is off.
    private func mark(_ t: Element, plain: String?, _ why: String) -> Outcome {
        let at = ScreenPoint(t.frame)
        lastPoint = at
        cursor(AgentCursorState(.showing, at: at, label: plain))
        showing = true
        showingFrame = t.frame
        return .refused(why)
    }

    /// Recognised text that passed every check just now, and what the window looked like then.
    private struct ClearText { let text: Element, look: Observation, takesClicks: Bool, picture: Int }
    private enum TextCheck { case clear(ClearText), stop(Outcome) }

    /// Clicks text the app reports no control for, after a Yes. The click goes to the app alone, so the user's
    /// pointer stays put, and the app may ignore it. Only where such a click is known not to arrive, none is sent and
    /// the pointer is borrowed instead. One click either way: if nothing changes, the first may only be slow, so the
    /// spot is marked and never pressed again.
    private func clickText(_ step: Step, _ t: Element, on seen: Observation, approved: Set<LockedCategory>, pointerOnly: Bool, label: String, plain: String?, started: Int) async -> Outcome {
        let to = ScreenPoint(t.frame), wait = timing.wait(.full, from: lastPoint, to: to)
        lastPoint = to
        cursor(AgentCursorState(.acting, at: to, travelMs: wait.travel, label: plain))
        if wait.total > 0 { await sleep(wait.total) }
        guard epoch == started else { return .cancelled(cutBefore) }

        defer { endBorrowing() }
        if pointerOnly, sink.acts {
            // The hand that answered the card may still be on its way.
            var waits = 0
            while now() - mouseMovedAt < Self.mouseRestS, waits < 25 { await sleep(200); waits += 1 }
            guard epoch == started else { return .cancelled(cutBefore) }
            guard now() - mouseMovedAt >= Self.mouseRestS else { return mark(t, plain: plain, Self.mouseBusy(t.text)) }
            let borrow = PointerBorrow(app: seen.app.name, why: plain ?? "use your pointer", expectedMs: timing.borrowNoticeMs + 200)
            note(.borrowingPointer(app: borrow.app, why: borrow.why, expectedMs: borrow.expectedMs))
            pointerBorrowed = true
            onEvent(.pointerBorrow(borrow))
            await sleep(timing.borrowNoticeMs)
            guard epoch == started else { return .cancelled(cutBefore) }
        }
        let spot: ClearText
        switch await checkText(step, t, on: seen, approved: approved, plain: plain, started: started) {
        case .stop(let o): return o
        case .clear(let c): spot = c
        }
        // The card promised nothing about the pointer.
        guard pointerOnly || spot.takesClicks else { return mark(spot.text, plain: plain, Self.onlyText(spot.text.text)) }
        let at = ScreenPoint(spot.text.frame)
        return await send(pointerOnly ? .clickWithPointer(at: at) : .clickInApp(at: at), to: spot, label: label, plain: plain, started: started)
    }

    private func endBorrowing() {
        guard pointerBorrowed else { return }
        pointerBorrowed = false
        note(.borrowEnded)
        onEvent(.pointerBorrow(nil))
    }

    /// Everything once more, on a picture taken now: the same text, the only one, nothing else under it, and nothing
    /// for the gate to ask that the Yes did not cover.
    private func checkText(_ step: Step, _ t: Element, on seen: Observation, approved: Set<LockedCategory>, plain: String?, started: Int) async -> TextCheck {
        await perception.rereadText()
        await perception.invalidate()
        let now = await look(taskApp)
        guard epoch == started else { return .stop(.cancelled(cutBefore)) }
        guard !now.unavailable, now.app.isSame(as: seen.app), now.focusedField?.secure != true,
              let again = ElementTracker.find(t, from: seen.elements, in: now.elements, texts: (seen.texts, now.texts)), Self.isOnlyOne(again, in: now),
              let picture = await perception.windowPicture(new: false) else { return .stop(.refused(Self.screenChanged(plain))) }
        let under: String, takesClicks: Bool
        switch await spot(again, on: now) {
        case .refused(let why): return .stop(.refused(why))
        case .clear(let found, let takes): under = found; takesClicks = takes
        }
        var step = step
        step.action = step.action.retargeted(to: again.id)
        guard case .confirm(let findings) = LockedListGate.judge(Self.gateRequest(step, held: held, target: again, on: now, under: under)),
              Set(findings.map(\.category)).isSubset(of: approved) else { return .stop(.refused(Self.changedWhileAnswering)) }
        guard epoch == started, state == .running else { return .stop(.cancelled(cutBefore)) }
        return .clear(ClearText(text: again, look: now, takesClicks: takesClicks, picture: picture))
    }

    /// Sends one click, then watches the window for a second and a half.
    private func send(_ click: InputEvent, to spot: ClearText, label: String, plain: String?, started: Int) async -> Outcome {
        guard HostedStep.current?.allowsStart() != false else { return .refused("The step took too long.") }
        let sentAt = Mono.now()
        do {
            try await sink.post(click)
            HostedStep.current?.started(at: sentAt)
        } catch EventSinkError.covered {
            return .refused(Self.covered(spot.text, app: spot.look.app.name))
        } catch EventSinkError.pointerMoved {
            if epoch == started { takeOver() }   // seen here before the input monitor reported it
            return .cancelled(cutBefore)
        } catch {
            note(.failed(action: label, detail: "could not send the click: \(error)"))
            return .failed(Self.couldNotFinish)
        }
        note(.posted(action: label, events: 1))
        endBorrowing()
        guard epoch == started else { return .cancelled(cutDuring) }
        cursor(AgentCursorState(.clicked, at: ScreenPoint(spot.text.frame)))
        guard sink.acts else { return .done }
        var seenAfter = false
        for _ in 0..<5 {
            await sleep(300)
            guard epoch == started else { return .cancelled(cutDuring) }
            guard let after = await perception.windowPicture(new: true) else { continue }
            if after != spot.picture { return .done }
            seenAfter = true
        }
        guard epoch == started else { return .cancelled(cutDuring) }
        guard seenAfter else { return .failed(Self.cannotSee(spot.text.text)) }
        return mark(spot.text, plain: plain, Self.nothingHappened(spot.text.text))
    }

    /// Whether the thing found after a Yes is the very one the Yes was for.
    private func isStill(_ t: Element, in observation: Observation, _ again: Element, in fresh: Observation) async -> Bool {
        if again.isRecognisedText { return Self.isOnlyOne(again, in: fresh) }
        return await perception.isSame(t.id, in: observation.snapshotId, as: again.id, in: fresh.snapshotId)
    }

    /// Whether no control or other text on the screen says the same. Not known when part of the list was cut.
    static func isOnlyOne(_ e: Element, in o: Observation) -> Bool {
        let words = LockedListGate.words(e.text)
        return !words.isEmpty && !o.truncated && !(o.elements + o.offscreen + o.withheld).contains { $0.id != e.id && LockedListGate.words($0.text) == words }
            && !o.texts.contains { LockedListGate.words($0.text) == words }
    }

    /// Everything the gate needs, from one observation. The default button, the focused control
    /// and recognised text are not on `Observation` yet, so they stay nil and the gate asks.
    static func gateRequest(_ step: Step, held: Modifiers, target: Element?, on o: Observation, under: String? = nil) -> GateRequest {
        GateRequest(action: step.action, heldModifiers: held, target: target, focused: o.focusedField, app: o.app,
                    modelRiskHigh: step.modelRiskHigh, modelUnsure: step.modelUnsure, recognisedText: under, dialogText: dialogText(around: target, in: o),
                    dialogCut: o.truncated || o.texts.count >= Config.maxTexts || (o.texts.isEmpty && !o.elements.contains { $0.fromPixels != true && isPlainText($0) }),
                    pageHost: o.pageHost)
    }

    private static func isPlainText(_ e: Element) -> Bool { ["text", "statictext", "heading"].contains(e.role.lowercased()) }

    /// The text around a button, for the OK/Continue/Yes rule: the window's plain text, since nothing says which of
    /// it is the dialog's, and the other elements in the target's named container, or with none every heading.
    static func dialogText(around target: Element?, in o: Observation) -> String? {
        guard let target else { return nil }
        let near = o.elements.filter { e in
            guard e.id != target.id else { return false }
            if let c = target.container { return e.container == c }
            return isPlainText(e)
        }
        let text = (near.map(\.text) + o.texts.map(\.text)).filter { !$0.isEmpty }.joined(separator: " ")
        return text.isEmpty ? nil : text
    }

    /// Asks once and waits for the first answer or the deadline, whichever comes first. A later
    /// answer for the same id is ignored, so a card can never approve a step after it lapsed.
    private func ask(_ request: ConfirmationRequest) async -> ConfirmationAnswer {
        let box = AnswerBox()
        let confirmer = self.confirmer
        let ms = timing.confirmTimeoutMs
        let asking = Task {
            let answer = await confirmer.confirm(request)
            if answer == .yes { HostedStep.current?.confirmed() }
            box.resolve(answer)
        }
        let deadline = Task { try? await Task.sleep(for: .milliseconds(ms)); if !Task.isCancelled { box.resolve(.timedOut) } }
        openQuestion = box
        let answer = await box.wait()
        if openQuestion === box { openQuestion = nil }
        asking.cancel(); deadline.cancel()
        return answer
    }

    /// The exact text the card shows: what will be typed, the control's label, or the keys.
    static func preview(_ step: Step, target: Element?, held: Modifiers) -> String {
        switch step.action {
        case .type(let text, _): return text
        case .click(let id, _): return target?.text ?? id
        case .key(let combo): return KeyCombo(combo.key, combo.modifiers.union(held)).label
        case .delegate(let c): return c.payload ?? c.action.humanLabel
        default: return step.action.label
        }
    }

    /// Typed text is the user's own words; everything else is something on screen.
    /// Nil for typed text with no span: it is not the user's words, so there is nothing to ask.
    static func origin(_ step: Step, app: String) -> ConfirmationRequest.Origin? {
        switch step.action {
        case .type(let text, _): return step.span.map { .userWords(text: text, span: $0) }
        case .delegate(let c) where c.payload != nil: return step.span.map { .userWords(text: c.payload!, span: $0) }
        default: return .screen(app: app)
        }
    }

    /// The app a delegated action brings to the front, if it opens one. Menu commands, scrolls
    /// and going back keep the pin.
    static func openedApp(by action: Action) -> (@Sendable (AppIdentity) -> Bool)? {
        switch action {
        case .openApp(let id, _): let id = id.lowercased(); return { $0.bundleId.lowercased() == id }
        case .openSite, .webSearch: return { LockedListGate.browserApps.contains($0.bundleId.lowercased()) }
        case .newNote: return { $0.bundleId.lowercased() == "com.apple.notes" }
        default: return nil
        }
    }

    /// "The screen changed before I could click Bold, so nothing was clicked." No element ids.
    static func screenChanged(_ plain: String?) -> String {
        guard let plain, let space = plain.firstIndex(of: " ") else {
            return "The screen changed before I could do that, so nothing was done."
        }
        let verb = plain[..<space].lowercased()
        let done = ["click": "clicked", "type": "typed", "press": "pressed", "scroll": "scrolled",
                    "open": "opened", "choose": "chosen"][verb] ?? "done"
        return "The screen changed before I could \(verb)\(plain[space...]), so nothing was \(done)."
    }

    /// The card's verb, from the action's type only.
    static func actionKind(_ action: AgentAction) -> ConfirmationActionKind {
        switch action {
        case .click: return .click
        case .type: return .type
        case .key(let combo) where combo.key == .named(.return) || combo.key == .named(.enter): return .pressReturn
        case .delegate(let c): return ConfirmationActionKind(c.action)
        case .key, .scroll, .holdModifiers, .releaseModifiers: return .other
        }
    }

    /// After a Yes, the fresh screen raised something the card did not show.
    public static let changedWhileAnswering = "The screen changed while you were answering, so nothing was done."

    /// Panel sentences for failures inside SpaceWalk (Pam). The details go to the notes only.
    public static let notFound = "I couldn't find that on screen, so nothing was done."
    public static let internalFault = "Something went wrong inside SpaceWalk, so nothing was done."
    public static let couldNotFinish = "I couldn't finish that step, so I stopped."

    public static let notYourWords = "That text isn't from your request, so nothing was typed."

    /// Panel sentences for cancels, pauses and answers (Pam; wireframe 04-stop-and-pause).
    public static let tookOverBefore = "You took over, so nothing was done."
    public static let tookOverDuring = "You took over partway through, so the step wasn't finished."
    /// A step cut off by Stop or the kill switch, not by the user's input (Pam).
    public static let stoppedBefore = "You stopped SpaceWalk, so nothing was done."
    public static let stoppedDuring = "You stopped SpaceWalk partway through, so the step wasn't finished."
    public static let pausedByYou = "You took over."
    public static let stoppedNotice = "Stopped."
    public static let isPaused = "SpaceWalk is paused, so nothing was done."
    public static let wasStopped = "SpaceWalk was stopped, so nothing was done."
    public static let saidNo = "You said no, so nothing was done."
    public static let noAnswer = "You didn't answer in time, so nothing was done."

    /// The cursor's label: a verb and the target's visible name ("Click Export", "Type in
    /// Search"). Never an element id, `Action.summary` or the text being typed.
    static func plainLabel(_ action: AgentAction, target: Element?, focused: FocusedField?) -> String? {
        func name(_ e: Element?) -> String? {
            guard let t = e?.text.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
            return t
        }
        func field() -> String? {
            name(target) ?? [focused?.label, focused?.placeholder].compactMap { $0 }.first { !$0.isEmpty }
        }
        switch action {
        case .click: return "Click " + (name(target) ?? "the \(target?.role ?? "control")")
        case .type: return field().map { "Type in \($0)" } ?? "Type"
        case .key(let combo): return "Press \(macKeyName(combo))"
        case .scroll(let lines, _): return (lines < 0 ? "Scroll up" : "Scroll down") + (name(target).map { " in \($0)" } ?? "")
        case .delegate(let c):
            switch c.action {
            case .spotifySearch(let name): return "Search Spotify for \(name)"
            case .openFile(let name, _): return "Find file \(name)"
            case .openApp(_, let app): return "Open \(app)"
            case .closeApp(_, let name): return "Quit \(name)"
            case .menuItem(_, let path):
                return "Choose " + (path.components(separatedBy: "›").last?.trimmingCharacters(in: .whitespaces) ?? path)
            case .clickElement: return "Click " + (name(target) ?? "the control")
            case .scroll(let d, _): return (d == .up ? "Scroll up" : "Scroll down") + (name(target).map { " in \($0)" } ?? "")
            case .goBack: return "Go back"
            case .openSite(_, let site): return "Open \(site)"
            case .webSearch(_, _, let site): return "Search \(site)"
            case .newNote: return "Make a new note"
            case .takePhoto: return "Take a photo"
            case .typeText: return "Type"
            case .pressEnter: return "Press Return"
            case .pressEscape: return "Press Escape"
            }
        case .holdModifiers, .releaseModifiers: return nil
        }
    }

    /// A key combination as a Mac user reads it: "Command-Delete", "Shift-Command-Z", "Return".
    static func macKeyName(_ combo: KeyCombo) -> String {
        let m = combo.modifiers
        var parts: [String] = []
        if m.contains(.function) { parts.append("Fn") }
        if m.contains(.control) { parts.append("Control") }
        if m.contains(.option) { parts.append("Option") }
        if m.contains(.shift) { parts.append("Shift") }
        if m.contains(.command) { parts.append("Command") }
        let key: String
        switch combo.key {
        case .character(" "): key = "Space"
        case .character(let c): key = c.uppercased()
        case .named(let n):
            switch n {
            case .return: key = "Return"
            case .enter: key = "Enter"
            case .tab: key = "Tab"
            case .space: key = "Space"
            case .escape: key = "Escape"
            case .delete: key = "Delete"
            case .forwardDelete: key = "Forward Delete"
            case .left: key = "Left Arrow"
            case .right: key = "Right Arrow"
            case .up: key = "Up Arrow"
            case .down: key = "Down Arrow"
            case .home: key = "Home"
            case .end: key = "End"
            case .pageUp: key = "Page Up"
            case .pageDown: key = "Page Down"
            default: key = n.rawValue.uppercased()      // f1...f12 -> F1...F12
            }
        }
        return (parts + [key]).joined(separator: "-")
    }

    /// The Guide fallback from design 02 C, shown when a click needs the real pointer and Drive is
    /// off. The cursor is left showing the target (Pam's wording).
    public static let needsDrive = "I can't click that without using your pointer. It's marked on screen: click it yourself, or turn on Drive mode in Settings > Safety."

    /// Text the app reports no control for: marked, not clicked.
    static func onlyText(_ text: String) -> String { "The app gives me nothing to press at “\(text)”. It's marked on screen: click it yourself." }
    static func mouseBusy(_ text: String) -> String { "You were using the mouse, so I left it alone. “\(text)” is marked on screen: click it yourself." }
    static func cannotSee(_ text: String) -> String { "I clicked “\(text)”, but I can't see whether it did anything." }
    static func nothingHappened(_ text: String) -> String { "I clicked “\(text)” but it may not have worked. It's marked on screen: give it a moment, and if nothing changes, click it yourself." }

    private enum ActResult { case outcome(Outcome), needsPointer }

    /// The refusal when another app's window covers the target (Pam's sentence, exactly).
    static func covered(_ target: Element?, app: String) -> String {
        let t = target?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let a = appName(app)
        return "I can't click \(t.isEmpty ? "that" : t) while \(a) is behind another window. Bring \(a) to the front, then ask again."
    }

    /// The task's app could not be read: it has quit, or the perception sees only the front app (Jim).
    public static func cantRead(_ app: String) -> String { "I can't read \(appName(app)) right now, so nothing was done." }

    /// An app's name for the panel: "the app" when it has none (Pam, as for the card).
    static func appName(_ app: String) -> String {
        let a = app.trimmingCharacters(in: .whitespacesAndNewlines)
        return a.isEmpty || a == "?" ? "the app" : a
    }

    /// "Click Export in Notes". When nothing is drawn the app is the only cue, so the plain part
    /// is shortened first and " in <app>" stays inside the 40-character cap.
    static func coveredLabel(_ plain: String?, app: String) -> String {
        let suffix = " in \(appName(app))"
        let head = plain ?? "Working"
        let room = AgentCursorState.labelLimit - suffix.count
        guard head.count > room, room > 1 else { return head + suffix }
        return String(head.prefix(room - 1)) + "…" + suffix
    }

    /// A hit-test finding as one sentence: "<why>, so nothing was clicked."
    static func wrongPoint(_ why: String) -> String {
        (why.prefix(1).uppercased() + why.dropFirst()) + ", so nothing was clicked."
    }

    private enum PointCheck { case clear, covered, wrong(String, detail: String), failed(String) }

    /// What is under each click point, read before anything is posted. Posts nothing.
    private func checkPoints(_ plan: EventPlanner.Plan) async -> PointCheck {
        var checked = false
        for case .mouseDown(_, let p, let id?) in plan.groups.joined() {
            checked = true
            do { try await sink.check(p, isOn: id) }
            catch EventSinkError.covered { return .covered }
            catch EventSinkError.unreadable {
                scope(.unknown)
                return .wrong("I can't tell what's under that spot", detail: "the hit test could not read the point")
            }
            catch EventSinkError.wrongElement(let why, let detail) { return .wrong(why, detail: detail) }
            catch { return .failed("could not check the click point: \(error)") }
        }
        if checked { scope(.front) }
        return .clear
    }

    /// The task's app and whether it is in front, for the panel's scope outline (Kevin's seam).
    /// Sent when it changes; `force` sends it again (just before a covered refusal).
    private func scope(_ visibility: WindowVisibility, force: Bool = false) {
        guard let app = pinnedApp?.name else { return }
        if !force, let s = scopeSent, s.app == app, s.visibility == visibility { return }
        scopeSent = (app, visibility)
        onEvent(.taskScope(app: app, visibility: visibility))
    }

    /// Shows the agent cursor, waits for it and for the borrowing notice, then posts the events.
    private func act(_ plan: EventPlanner.Plan, label: String, plain: String?, target: Element?, app: String, started: Int, pace: Pace, typing: Bool) async -> ActResult {
        // The target app behind another window: no cursor over the front app, only a label
        // that names the app (Kevin, Pam), and nothing posted.
        func coveredRefusal() -> ActResult {
            scope(.covered)
            cursor(AgentCursorState(.acting, at: nil, label: Self.coveredLabel(plain, app: app)))
            return .outcome(.refused(Self.covered(target, app: app)))
        }
        func pointRefusal(_ c: PointCheck) -> ActResult? {
            switch c {
            case .clear: return nil
            case .covered: return coveredRefusal()
            case .wrong(let why, let detail):
                note(.failed(action: label, detail: detail))
                return .outcome(.refused(Self.wrongPoint(why)))
            case .failed(let why):
                note(.failed(action: label, detail: why))
                return .outcome(.failed(Self.couldNotFinish))
            }
        }
        // Checked before the cursor flies and the borrowing notice shows.
        if let r = pointRefusal(await checkPoints(plan)) { return r }
        // A background press acts on the element, not the point, so a covered target is still
        // pressed. Only the cursor stays off the front app: no position, a label naming the app
        // (Kevin). A point the hit test can't read counts as covered, for display only.
        var hidden = false
        for case .press(let id, let p) in plan.groups.joined() {
            do { try await sink.check(p, isOn: id); scope(.front) }
            catch EventSinkError.covered { hidden = true; scope(.covered) }
            catch { hidden = true; scope(.unknown) }
        }
        // The cursor travels and rests on the target before the action. A step that does not
        // wait (keys, typing into the focused field, a harmless step) shows the ring at the target at once.
        let to: ScreenPoint? = hidden ? nil : (plan.point ?? lastPoint)
        let wait = timing.wait(pace, from: lastPoint, to: to)
        var waitMs = wait.total
        if plan.movesPointer {
            waitMs = max(waitMs, timing.borrowNoticeMs)
            let borrow = PointerBorrow(app: app, why: plain ?? "use your pointer", expectedMs: waitMs + 100 * plan.groups.count)
            note(.borrowingPointer(app: borrow.app, why: borrow.why, expectedMs: borrow.expectedMs))
            onEvent(.pointerBorrow(borrow))
            pointerBorrowed = true
        }
        if let to { lastPoint = to }
        cursor(hidden ? AgentCursorState(.acting, at: nil, label: Self.coveredLabel(plain, app: app))
                      : AgentCursorState(typing && !plan.movesPointer ? .typing : .acting, at: to, travelMs: wait.travel, label: plain))
        if waitMs > 0 {
            await sleep(waitMs)
            // Moving the mouse while the pointer is borrowed ends the borrowing, like any takeover.
            guard epoch == started else { return .outcome(.cancelled(cutBefore)) }
        }

        // The real pointer must land on the target: another app's window may cover it now.
        // Checked again after the wait and before the first event, so nothing at all is posted.
        if let r = pointRefusal(await checkPoints(plan)) { return r }

        // 3. The events, a whole group at a time, checking for a takeover before each group.
        var posted = 0
        for group in plan.groups {
            guard epoch == started else {
                if posted > 0 { note(.posted(action: label, events: posted)) }
                return .outcome(.cancelled(cutDuring))
            }
            for event in group {
                if posted == 0, HostedStep.current?.allowsStart() == false {
                    return .outcome(.refused("The step took too long."))
                }
                if posted == 0, SpeechTiming.current?.claim() == false {
                    return .outcome(.cancelled("You kept speaking."))
                }
                let sentAt = Mono.now()
                do {
                    try await sink.post(event)
                    if posted == 0 { HostedStep.current?.started(at: sentAt) }
                    posted += 1
                } catch EventSinkError.backgroundUnavailable where posted == 0 {
                    return .needsPointer
                } catch EventSinkError.covered {
                    note(.posted(action: label, events: posted))
                    return coveredRefusal()
                } catch EventSinkError.wrongElement(let why, let detail) {
                    note(.posted(action: label, events: posted))
                    note(.failed(action: label, detail: detail))
                    return .outcome(.refused(Self.wrongPoint(why)))
                } catch {
                    note(.posted(action: label, events: posted))
                    note(.failed(action: label, detail: "could not send input: \(error)"))
                    return .outcome(.failed(Self.couldNotFinish))
                }
            }
        }
        note(.posted(action: label, events: posted))
        // The click ripple plays only once the click has been posted.
        if plan.groups.joined().contains(where: {
            switch $0 { case .mouseDown, .press: return true; default: return false }
        }) {
            cursor(AgentCursorState(.clicked, at: to))
        }
        return .outcome(.done)
    }

    // MARK: interruption

    /// Every input event the monitor sees. Our own tagged events are ignored.
    public func observe(_ o: InputObservation) {
        guard !o.isOurs else { return }
        if killSwitch.trips(o, at: now()) { stop(); return }
        if o.kind == .mouseMove { mouseMovedAt = now() }
        // The user clicked what the showing mark pointed at: they did what we asked.
        if showing, o.kind == .mouseDown, let p = o.location, let f = showingFrame,
           p.x >= f.x, p.x <= f.x + f.width, p.y >= f.y, p.y <= f.y + f.height {
            showing = false; showingFrame = nil
            cursor(AgentCursorState(.idle, at: lastPoint))
        }
        guard state == .running || !queue.isEmpty || openTasks > 0 else { return }
        if o.kind == .appActivated, now() < ownActivationUntil { return }
        // The user is using SpaceWalk's own panel. Esc twice and the hotkey were checked above.
        if let ownPid, o.targetPid == ownPid, !pointerBorrowed { return }
        // Drive mode: during a request any input of the user's cancels, as with the pointer borrowed.
        if o.cancels(targetApp: targetApp, pointerBorrowed: pointerBorrowed || (allowPointer && openTasks > 0)) {
            takeOver(reason: nil, taskAppInFront: !(o.kind == .appActivated && o.targetPid != targetApp))
        }
    }

    /// The user took over (see `InputObservation.cancels`): cancel every queued action and pause.
    public func takeOver(reason: String? = nil) { takeOver(reason: reason, taskAppInFront: true) }

    private func takeOver(reason: String?, taskAppInFront: Bool) {
        guard state == .ready || state == .running else { return }
        let dropped = cancelAll()
        lastCut = .takeover
        state = .paused
        stopReadingText()
        note(.tookOver(dropped: dropped))
        // The ring and its Clear square mark where SpaceWalk stopped. Over another app's window
        // they would mark the wrong thing, so then they get no position (Pam).
        cursor(AgentCursorState(.paused, at: taskAppInFront && cursorShown ? lastPoint : nil))
        // The struck-through steps in the panel show what was dropped (wireframe 04).
        onEvent(.cancelled(reason: reason ?? Self.pausedByYou))
    }

    /// At once: the request itself ends only when its decider has answered.
    private func stopReadingText() { Task { [perception] in await perception.readText(false) } }

    /// The kill switch or the Stop button: cancel everything and stop the task.
    public func stop() {
        let dropped = cancelAll()
        lastCut = .stop
        state = .stopped
        stopReadingText()
        beginTask()
        note(.stopped(dropped: dropped))
        cursor(.hidden)
        onEvent(.cancelled(reason: Self.stoppedNotice))
    }

    /// The mouse corner while voice is paused (#69). The physical panic path stops the task if
    /// the panel holds the shared lock (`requestOpen`), or if anything is queued, running or still
    /// being decided, read here rather than trusted to the lock alone. An idle runner gets no stop
    /// notice.
    public func stopIfActing(requestOpen: Bool) {
        if requestOpen || state == .running || !queue.isEmpty || openTasks > 0 { stop() }
    }

    /// The only way back after a takeover or a stop. Cancelled steps stay cancelled.
    public func resume() {
        guard state == .paused || state == .stopped else { return }
        state = .ready
        beginTask()
        note(.resumed)
        cursor(AgentCursorState(.idle, at: lastPoint))
    }

    @discardableResult
    private func cancelAll() -> Int {
        epoch += 1
        openQuestion?.resolve(.no)   // the card goes now; its asking task is cancelled
        openQuestion = nil
        let n = queue.count
        queue.removeAll()
        held = []
        return n
    }
}

/// The phase 2 executor behind the `Executing` seam. Every candidate passes the locked-list gate
/// in the runner. Clicks, typing at the caret, Enter and Escape become tagged events; everything
/// else (open an app, a menu command, a URL, a scroll) goes to `inner` once it has passed.
public struct GatedExecutor: Executing {
    public let runner: ActionRunner
    /// Finds the user's words for a candidate's typed text: `SpanSet.payload(text:)?.range` of
    /// the batch it came from. Nil means the text is not the user's words.
    public let span: @Sendable (Candidate) -> Range<Int>?
    public init(runner: ActionRunner, span: @escaping @Sendable (Candidate) -> Range<Int>? = { _ in nil }) {
        self.runner = runner; self.span = span
    }

    /// Kevin's ruling on #23: `batch.spans.payload(text: decision.textSpan ?? candidate.payload)?.range`.
    public static func span(in spans: SpanSet, text: String?) -> Range<Int>? { text.flatMap { spans.payload(text: $0)?.range } }

    /// `Candidate.tier` is fixed by the action's kind (every click is `.gated`), not rated by a
    /// model, so it does not raise the step: the locked list judges what is clicked.
    /// `riskHigh` is the decider's own rating of the step, which does raise it to a confirmation.
    public static func steps(for c: Candidate, span: Range<Int>? = nil, decided: Element? = nil, on seen: Observation? = nil, riskHigh: Bool = false, unsure: Bool = false, app: AppIdentity? = nil) -> [ActionRunner.Step] {
        func step(_ a: AgentAction) -> ActionRunner.Step {
            var s = ActionRunner.Step(a, modelRiskHigh: riskHigh, modelUnsure: unsure, origin: c, span: span, decided: decided, app: app)
            s.decidedOn = seen
            return s
        }
        let times = c.action.repeatable ? max(1, c.repeats) : 1
        switch c.action {
        case .clickElement(let id): return [step(.click(elementId: id))]
        case .typeText(let text, .insert): return [step(.type(text: c.payload ?? text, elementId: c.targetElementId))]
        case .pressEnter: return Array(repeating: step(.key(.named(.return))), count: times)
        case .pressEscape: return Array(repeating: step(.key(.named(.escape))), count: times)
        default: return [step(.delegate(c))]
        }
    }

    public func execute(_ candidate: Candidate, observation: Observation) async -> ExecutionOutcome {
        await execute(candidate, observation: observation, riskHigh: false, since: nil)
    }

    /// - Parameter mark: the runner's `mark` from before the step was decided.
    public func execute(_ candidate: Candidate, observation: Observation, riskHigh: Bool, unsure: Bool = false, since mark: Int?) async -> ExecutionOutcome {
        let t0 = Mono.now()
        func out(_ status: DispatchStatus, _ detail: String) -> ExecutionOutcome {
            ExecutionOutcome(result: ActionResult(dispatchId: "", status: status, detail: detail, tookMs: (Mono.now() - t0) * 1000),
                             verification: Verification(dispatchId: "", expected: candidate.expectedPostcondition, observed: "",
                                                        outcome: .unknown, evidence: .none, nextStep: "observe"))
        }
        let decided = candidate.targetElementId.flatMap { observation.element(id: $0) }
        // Without the element there is nothing to find again but an id, and ids change with every look.
        guard candidate.targetElementId == nil || decided != nil else { return out(.failed, ActionRunner.screenChanged(nil)) }
        let steps = Self.steps(for: candidate, span: span(candidate), decided: decided, on: observation, riskHigh: riskHigh, unsure: unsure, app: observation.app)
        guard await runner.enqueue(steps, since: mark) else {
            return out(.failed, await runner.refusal)
        }
        let results = await runner.run()
        // The first step that did not finish decides; a candidate stops at its first No.
        guard let last = results.first(where: { $0.1 != .done })?.1 ?? (results.count == steps.count ? results.last?.1 : nil) else {
            return out(.failed, await runner.state == .stopped ? ActionRunner.stoppedBefore : ActionRunner.tookOverBefore)
        }
        switch last {
        case .done: return out(.acknowledged, "Done.")
        case .delegated(let o): return o
        // A refusal is one sentence for the panel (Pam): no "refused:" in front of it.
        case .refused(let why): return out(.failed, why)
        case .declined(let a): return out(.failed, a == .timedOut ? ActionRunner.noAnswer : ActionRunner.saidNo)
        // Every reason is a full sentence; the panel shows it as it is.
        case .cancelled(let why): return out(.failed, why)
        case .failed(let why): return out(.failed, why)
        }
    }
}
