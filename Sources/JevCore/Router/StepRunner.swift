import Foundation

/// What the steps that verified left behind, for the steps after them and for a new plan: the app and tab the last
/// verified step ended on, and the steps themselves. Read from our own look after each step, never from the screen's text.
public struct PlanReferences: Sendable, Equatable {
    /// The app the last verified step left in front: the note or tab it opened is in it.
    public var app: AppIdentity?
    /// That app's front tab host, in a browser.
    public var host: String?
    /// The steps that ran and held, in order.
    public var verified: [PlanStep] = []
    public init(app: AppIdentity? = nil, host: String? = nil, verified: [PlanStep] = []) { self.app = app; self.host = host; self.verified = verified }
}

/// The plan as the notch shows it: one short line that ticks as steps verify.
public struct PlanChecklist: Sendable, Equatable {
    public enum State: Sendable, Equatable { case pending, running, verified, failed }
    public struct Item: Sendable, Equatable {
        public var label: String
        public var state: State
        public init(_ label: String, _ state: State) { self.label = label; self.state = state }
    }
    public var items: [Item]
    public init(_ items: [Item]) { self.items = items }

    /// "1/3 ✓ New tab · ▸ Visit github.com · Find in page": the count, the last step done, the one running and the next.
    public var line: String {
        let done = items.filter { $0.state == .verified }.count
        let at = items.firstIndex { $0.state != .verified } ?? items.count
        let start = max(0, min(at - 1, items.count - 3))
        let window = items[start..<min(items.count, start + 3)]
        let marks = window.map { item -> String in
            let label = item.label.count > 22 ? String(item.label.prefix(21)) + "…" : item.label
            switch item.state {
            case .verified: return "✓ " + label
            case .failed: return "✗ " + label
            case .running: return "▸ " + label
            case .pending: return label
            }
        }
        return "\(done)/\(items.count) " + marks.joined(separator: " · ")
    }
}

/// Steps as a planner streams them: the first can run while the rest are still on the way.
actor PlanFeed {
    enum Next: Equatable { case step(PlanStep), end, invalid }
    private(set) var steps: [PlanStep] = []
    private var finished = false, invalid = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var reader: Task<Void, Never>?
    private let changed: @Sendable () -> Void

    /// `accept` checks each step as it comes: the first that fails it ends the feed as invalid.
    init(_ stream: AsyncThrowingStream<PlanStep, Error>, accept: @escaping @Sendable (PlanStep) -> Bool, changed: @escaping @Sendable () -> Void) {
        self.changed = changed
        Task { await self.read(stream, accept) }
    }

    private func read(_ stream: AsyncThrowingStream<PlanStep, Error>, _ accept: @escaping @Sendable (PlanStep) -> Bool) {
        reader = Task {
            do {
                for try await step in stream {
                    guard !finished else { return }
                    guard accept(step) else { finish(invalid: true); return }
                    steps.append(step)
                    wake()
                    changed()
                }
                finish(invalid: false)
            } catch {
                finish(invalid: true)
            }
        }
    }

    private func wake() { let w = waiters; waiters = []; for c in w { c.resume() } }

    func finish(invalid: Bool) {
        guard !finished else { return }
        finished = true
        self.invalid = invalid
        reader?.cancel()
        wake()
    }

    /// Step `i`, waiting for it if the planner is still on its way to it.
    func next(_ i: Int) async -> Next {
        while true {
            if i < steps.count { return .step(steps[i]) }
            if finished { return invalid ? .invalid : .end }
            await withCheckedContinuation { waiters.append($0) }
        }
    }
}

/// How one step went, as its runner saw it.
public enum StepOutcome: Sendable, Equatable {
    /// Its post-condition held. The app and host it ended on, for the steps after.
    case verified(app: AppIdentity?, host: String?)
    /// It ran, or could not start, and its post-condition did not hold: worth one more try. `why` is a token of ours.
    case missed(why: String)
    /// Refused, declined, failed outright, cancelled or shown in a dry run: the plan stops, with the step's own end.
    case stop
}

/// How a plan ended.
public enum PlanEnd: Sendable, Equatable {
    case done
    /// The step's own end stands (a refusal, a stop, a dry run).
    case stopped
    case tooManySteps
    /// A step missed twice and a new plan did not get past it. `why` is a token of ours; `step` the one that missed.
    case failed(why: String, step: PlanStep?)
}

/// Runs a whole plan with no questions: each step, its post-condition, one more try on a miss, then one new plan from a
/// fresh look, then one "Failed" line. The step's own work (look, gate, run, check) is `execute`'s.
public struct StepRunner: Sendable {
    public typealias Execute = @Sendable (_ step: PlanStep, _ refs: PlanReferences, _ attempt: Int) async -> StepOutcome
    /// A new plan for what is left, from a fresh look, after `missed` missed twice: checked already. Nil when there is none.
    public typealias Replan = @Sendable (_ refs: PlanReferences, _ missed: PlanStep) async -> [PlanStep]?
    /// One step's attempt: its id, the attempt (1, 2, or 3 and up after a new plan), how it went and how long it took.
    public typealias Timed = @Sendable (_ step: PlanStep, _ attempt: Int, _ result: String, _ ms: Double) -> Void

    /// A hosted recovery takes over on the first failed check. Never run local retries in that case.
    var failFast = false
    public var maxSteps: Int
    public var label: @Sendable (PlanStep) -> String
    public init(maxSteps: Int = 12, label: @escaping @Sendable (PlanStep) -> String = { $0.id }) { self.maxSteps = maxSteps; self.label = label }

    /// A step whose repeat could do harm once its result is uncertain: a send, a payment, a delete. Never tried again.
    public static func repeatable(_ id: String) -> Bool {
        let verb = id.split(separator: ".").last.map(String.init) ?? id
        return !["send", "reply", "post", "pay", "buy", "order", "delete", "trash", "submit", "forward", "call", "transfer", "remove", "empty"]
            .contains { verb.contains($0) }
    }

    /// `accept` checks each step as it streams in: one that fails it counts as a plan that went wrong.
    public func run(_ plan: AsyncThrowingStream<PlanStep, Error>, accept: @escaping @Sendable (PlanStep) -> Bool,
                    execute: Execute, replan: Replan, checklist: @escaping @Sendable (PlanChecklist) -> Void = { _ in },
                    timed: Timed = { _, _, _, _ in }) async -> PlanEnd {
        await run(feed: PlanFeed(plan, accept: accept, changed: {}), execute: execute, replan: replan, checklist: checklist, timed: timed)
    }

    func run(feed first: PlanFeed, execute: Execute, replan: Replan, checklist: @escaping @Sendable (PlanChecklist) -> Void = { _ in },
             timed: Timed = { _, _, _, _ in }) async -> PlanEnd {
        let state = ChecklistState(label: label, publish: checklist)
        var feed = first
        var refs = PlanReferences()
        var i = 0, ran = 0, replanned = false
        defer { Task { [feed] in await feed.finish(invalid: false) } }

        /// One new plan from a fresh look, for what is left. False when there is none or it was used.
        func newPlan(after missed: PlanStep) async -> Bool {
            guard !failFast, !replanned, Self.repeatable(missed.id), let steps = await replan(refs, missed), !steps.isEmpty else { return false }
            replanned = true
            await feed.finish(invalid: false)
            feed = PlanFeed(AsyncThrowingStream { c in for step in steps { c.yield(step) }; c.finish() }, accept: { _ in true }, changed: {})
            i = 0
            state.replan()
            return true
        }

        while true {
            if Task.isCancelled { return .stopped }
            let next = await withTaskCancellationHandler { await feed.next(i) } onCancel: { [feed] in Task { await feed.finish(invalid: false) } }
            guard !Task.isCancelled else { return .stopped }
            let step: PlanStep
            switch next {
            case .end:
                if refs.verified.isEmpty { return .failed(why: replanned ? "replan_empty" : "plan_empty", step: nil) }
                return .done
            case .invalid:
                // A planner answered with a workflow that was not on offer, or failed partway. Its steps so far stand.
                if await newPlan(after: PlanStep(id: "plan")) { continue }
                return .failed(why: "plan_invalid", step: nil)
            case .step(let s):
                step = s
            }
            state.show(await feed.steps, from: i)
            var attempt = replanned ? 3 : 1
            while true {
                guard ran < maxSteps else { return .tooManySteps }
                let start = Mono.now()
                let outcome = await execute(step, refs, attempt)
                ran += 1
                let token: String = switch outcome {
                case .verified: "verified"
                case .missed(let why): "missed:" + why
                case .stop: "stopped"
                }
                timed(step, attempt, token, (Mono.now() - start) * 1000)
                switch outcome {
                case .verified(let app, let host):
                    refs.app = app ?? refs.app
                    refs.host = app == nil ? refs.host : host
                    refs.verified.append(step)
                    state.verified()
                    i += 1
                case .stop:
                    state.failed()
                    return .stopped
                case .missed(let why):
                    if !failFast, attempt == 1 || attempt == 3, Self.repeatable(step.id) { attempt += 1; continue }
                    state.failed()
                    if await newPlan(after: step) { break }
                    return .failed(why: Self.repeatable(step.id) ? "step_unverified:\(step.id):\(why)" : "no_retry:\(step.id):\(why)", step: step)
                }
                break
            }
        }
    }
}

/// The checklist as it stands: the steps that verified, then the rest of the current plan.
private final class ChecklistState: @unchecked Sendable {
    private let lock = NSLock()
    private var done: [PlanChecklist.Item] = []
    private var rest: [PlanChecklist.Item] = []
    private let label: @Sendable (PlanStep) -> String
    private let publish: @Sendable (PlanChecklist) -> Void

    init(label: @escaping @Sendable (PlanStep) -> String, publish: @escaping @Sendable (PlanChecklist) -> Void) { self.label = label; self.publish = publish }

    private func send() { let list = lock.withLock { PlanChecklist(done + rest) }; publish(list) }

    /// The plan's steps from `index` on, the first of them running.
    func show(_ steps: [PlanStep], from index: Int) {
        lock.withLock { rest = steps.dropFirst(index).enumerated().map { PlanChecklist.Item(label($0.element), $0.offset == 0 ? .running : .pending) } }
        send()
    }
    func verified() {
        lock.withLock { if !rest.isEmpty { var first = rest.removeFirst(); first.state = .verified; done.append(first) } }
        send()
    }
    func failed() {
        lock.withLock { if !rest.isEmpty { rest[0].state = .failed } }
        send()
    }
    /// A new plan replaces what was left; the steps that verified stay ticked.
    func replan() { lock.withLock { rest = [] } }
}
