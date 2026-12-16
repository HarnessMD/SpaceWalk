import Foundation

/// Runs one typed request: look at the screen, build the actions, let the decider pick one, run it,
/// look again, until it is done or cannot go on. It acts through `run` only, which must be the gated
/// runner: this loop asks nothing and allows nothing by itself.
public actor TypedLoop {
    /// One picked action, for the gated runner.
    public struct Pick: Sendable {
        public var candidate: Candidate
        /// Where its text stands in the user's words.
        public var span: Range<Int>?
        /// The model's view, which can only make the gate stricter.
        public var riskHigh: Bool
        public var observation: Observation
        /// The runner's mark from before the decision.
        public var mark: Int
    }
    public typealias Run = @Sendable (Pick) async -> ExecutionOutcome

    public enum End: Sendable, Equatable {
        case done
        /// The decider calls it done, but nothing on the screen changed.
        case unchanged
        case notForMe
        /// The target is not in the element list; needs the vision fallback.
        case needsVision
        /// The same action again on the same screen, or nothing to do after several looks.
        case stuck
        /// The decider failed, or answered with something that was not on offer.
        case undecided
        /// The task's app could not be read: it has quit, or the perception cannot see it behind another.
        case unreadable(app: String)
        /// A step was refused, declined or failed. One sentence for the panel.
        case failed(String)
        case tooManySteps
        /// A newer request, a stop or a takeover came in between.
        case cancelled
        /// A dry run went as far as it can. The steps it showed, in a person's words.
        case shown([String])
    }

    public struct Limits: Sendable {
        public var steps = 12, waits = 3
        /// Time for the screen to react after an action, and between looks while waiting.
        public var settleMs = 300, waitMs = 500
        public init() {}
    }

    private let perception: any Perceiving
    private let decider: any Decider
    private let limits: Limits
    private let apps: [Config.AppEntry]
    private let customInstructions: String
    private let mark: @Sendable () async -> Int
    private let app: @Sendable () async -> AppIdentity?
    private let run: Run
    private let dryRun: @Sendable () -> Bool
    private var epoch = 0
    private var shown: [(action: Action, words: String)] = []
    /// The user's words of the latest request, for `resume`.
    private var words: String?

    /// - Parameters:
    ///   - app: the app the task is pinned to, asked before every look. nil means the one in front.
    ///   - apps: the apps installed on this Mac, so the user can open one that is not in `Config.apps`.
    ///   - dryRun: asked once, when a request starts. `run` shows steps and does nothing, so the screen never answers. Each action is shown
    ///     once, and the request ends with the list instead of `done` or `unchanged`.
    public init(perception: any Perceiving, decider: any Decider, customInstructions: String = "", limits: Limits = Limits(), apps: [Config.AppEntry] = [], dryRun: @autoclosure @escaping @Sendable () -> Bool = false,
                mark: @escaping @Sendable () async -> Int = { 0 }, app: @escaping @Sendable () async -> AppIdentity? = { nil }, run: @escaping Run) {
        self.perception = perception; self.decider = decider; self.customInstructions = customInstructions; self.limits = limits; self.apps = apps; self.mark = mark; self.app = app; self.run = run; self.dryRun = dryRun
    }

    /// Ends the request that is running. Its step in flight is the runner's to stop.
    public func stop() { epoch += 1 }

    private func isCurrent(_ mine: Int, _ before: Int) async -> Bool { await mark() == before && mine == epoch }

    /// The same request again, from a fresh look at the screen. Nothing happens if there was none.
    public func resume() async -> End {
        guard let words else { return .cancelled }
        return await start(words)
    }

    /// `raw` is the user's own words, never screen text. Replaces a request that is still running.
    public func start(_ raw: String) async -> End {
        epoch += 1
        words = raw
        shown = []
        let mine = epoch, dry = dryRun(), end = await go(raw, mine, dry)
        guard dry, mine == epoch, !shown.isEmpty else { return end }
        switch end {
        case .cancelled, .failed, .unreadable: return end
        default: return .shown(shown.map(\.words))
        }
    }

    private func go(_ raw: String, _ mine: Int, _ dryRun: Bool) async -> End {
        let spans = Spans.extract(from: raw), now = Mono.now(), id = Ident.make("u")
        let utterance = Utterance(id: id, physicalId: id, revision: 1, rawText: raw, isFinal: true, startedAt: now, updatedAt: now, intentEpoch: mine)
        var last: (action: Action, outcome: ExecutionOutcome, before: Observation)?
        var changed = false, steps = 0, waits = 0

        while true {
            let mark = await mark()
            await perception.invalidate()
            let seen = await perception.observe(app: await app())
            guard mine == epoch else { return .cancelled }
            // An empty look is never put to the decider.
            if seen.unavailable { return await isCurrent(mine, mark) ? .unreadable(app: seen.app.name) : .cancelled }
            if let last, !last.before.sameScreen(as: seen) || last.outcome.verification.outcome == .verified { changed = true }

            let batch = DecisionBatch(snapshotId: seen.snapshotId, intentEpoch: mine, utterance: utterance, customInstructions: customInstructions, observation: seen,
                                      candidates: StepCandidates.build(from: seen, words: raw, spans: spans, apps: apps), spans: spans,
                                      lastResult: last?.outcome.result, lastVerification: last?.outcome.verification)
            let answer: StepDecisions
            do { answer = try await decider.decide(batch) } catch {
                return await isCurrent(mine, mark) ? .undecided : .cancelled
            }
            guard await isCurrent(mine, mark) else { return .cancelled }
            guard answer.isConsistent(with: batch) else { return .undecided }
            guard answer.forMe.value else { return .notForMe }
            if answer.taskDone.value || answer.action == .done { return changed ? .done : .unchanged }

            switch answer.action {
            case .done: return .unchanged
            case .askVision: return .needsVision
            case .wait:
                waits += 1
                guard waits <= limits.waits else { return .stuck }
                try? await Task.sleep(for: .milliseconds(limits.waitMs))
            case .candidate(let id):
                guard var pick = batch.candidates.first(where: { $0.id == id }) else { return .stuck }
                let span = spans.payload(text: answer.textSpan ?? pick.payload ?? "")
                if case .typeText(_, let placement) = pick.action {
                    guard let span else { return .stuck }
                    pick.action = .typeText(text: span.text, placement: placement)
                    pick.payload = span.text
                }
                if let last, last.action == pick.action, !pick.action.repeatable, last.before.sameScreen(as: seen) { return .stuck }
                if dryRun, shown.contains(where: { $0.action == pick.action }) { return .stuck }
                guard steps < limits.steps else { return .tooManySteps }
                steps += 1; waits = 0
                let outcome = await run(Pick(candidate: pick, span: span?.range, riskHigh: answer.risk.level >= .high, observation: seen, mark: mark))
                guard mine == epoch else { return .cancelled }
                // A No from the user, a refusal and a failure all end the request: none is retried.
                if outcome.result.status == .failed { return .failed(outcome.result.detail) }
                last = (pick.action, outcome, seen)
                if dryRun {
                    shown.append((pick.action, pick.plainWords))
                    if pick.action.leavesTheScreen { return .stuck }
                }
                try? await Task.sleep(for: .milliseconds(limits.settleMs))
            }
            guard mine == epoch else { return .cancelled }
        }
    }
}

extension Observation {
    /// Whether two looks show the same thing, whenever they were taken.
    func sameScreen(as other: Observation) -> Bool {
        var a = self, b = other
        a.snapshotId = ""; b.snapshotId = ""
        a.takenAt = 0; b.takenAt = 0
        a.tookMs = 0; b.tookMs = 0
        return a == b
    }
}
