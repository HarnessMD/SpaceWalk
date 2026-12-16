import Foundation
import Synchronization

/// The session behind the panel's text field: each request runs through `TypedLoop`, and every step
/// through the real `ActionRunner`, whose gate, confirmation and takeover rules decide what happens.
///
/// The panel's host builds the runner, so the runner is attached afterwards, before the first request.
public actor TypedSession: Replanning {
    private let perception: any Perceiving
    private let decider: any Decider
    private let customInstructions: String
    private let limits: TypedLoop.Limits
    private let dryRun: Bool
    private let onEvent: @Sendable (SessionEvent) -> Void
    private nonisolated let loop = Mutex<TypedLoop?>(nil)
    private var current: Task<Void, Never>?
    private var requests = 0

    /// - Parameters:
    ///   - dryRun: only how the request is told: it ends with the steps it showed. It stops nothing from being
    ///     sent by itself. The runner must have `DryRunSink` and `DryRunExecutor`, as `TypedPanel(dryRun:)` gives it.
    ///   - onEvent: gets `.executed` for every step and a `.notice` when a request ends without
    ///     being done. The runner sends its own events.
    public init(perception: any Perceiving, decider: any Decider, customInstructions: String = "", limits: TypedLoop.Limits = TypedLoop.Limits(), dryRun: Bool = false,
                onEvent: @escaping @Sendable (SessionEvent) -> Void = { _ in }) {
        self.perception = perception; self.decider = decider; self.customInstructions = customInstructions; self.limits = limits; self.dryRun = dryRun; self.onEvent = onEvent
    }

    public nonisolated func attach(_ runner: ActionRunner) {
        let onEvent = onEvent, dryRun = dryRun
        let made = TypedLoop(perception: perception, decider: decider, customInstructions: customInstructions, limits: limits, dryRun: dryRun, mark: { await runner.mark }, app: { await runner.taskApp }) { pick in
            let id = Ident.make("d"), at = Mono.now()
            // Opening an app or choosing a menu command moves no cursor: say it, and leave time to read it.
            if dryRun, pick.candidate.targetElementId == nil {
                onEvent(.agentCursor(AgentCursorState(.acting, label: pick.candidate.plainWords)))
                try? await Task.sleep(for: .milliseconds(Self.dryRunShowMs))
            }
            var outcome = await GatedExecutor(runner: runner, span: { _ in pick.span })
                .execute(pick.candidate, observation: pick.observation, riskHigh: pick.riskHigh, since: pick.mark)
            if dryRun, outcome.result.detail == ActionRunner.saidNo { outcome.result.detail = Self.wouldAsk }
            outcome.result.dispatchId = id; outcome.verification.dispatchId = id
            onEvent(.executed(LedgerEntry(dispatchId: id, utteranceId: "typed", revision: 1, snapshotId: pick.observation.snapshotId, candidateId: pick.candidate.id,
                                          dispatchedAt: at, status: outcome.result.status), outcome))
            return outcome
        }
        loop.withLock { $0 = made }
    }

    public func replan(_ instruction: String) async { await begin { await $0.start(instruction) } }
    public func continueTask() async { await begin { await $0.resume() } }

    /// One request at a time: the one before is told to stop, and its step in flight ends first.
    private func begin(_ work: @escaping @Sendable (TypedLoop) async -> TypedLoop.End) async {
        guard let loop = loop.withLock({ $0 }) else { return }
        requests += 1
        let mine = requests
        await loop.stop()
        await current?.value
        guard mine == requests else { return }
        let task = Task { [onEvent] in
            if let sentence = Self.sentence(for: await work(loop)) { onEvent(.notice(sentence)) }
        }
        current = task
        await task.value
    }

    static let dryRunShowMs = 900
    /// No one was asked in a dry run, so "You said no" would be wrong.
    static let wouldAsk = "Dry run: I would ask you before this step, so I stopped there. Nothing was sent."

    /// What the panel says about a request that did not get done. Nil when there is nothing to add: it is
    /// done, the failed step has said why, or the user stopped it.
    static func sentence(for end: TypedLoop.End) -> String? {
        switch end {
        case .done, .failed, .cancelled: nil
        case .shown(let steps): "Dry run, nothing was sent. " + steps.enumerated().map { "\($0.offset + 1). \($0.element)." }.joined(separator: " ")
        case .unchanged: "Nothing changed on screen, so I stopped."
        case .notForMe: "I didn't take that as a request, so nothing was done."
        case .needsVision: "I couldn't find what I need on screen, so I stopped."
        case .stuck: "I couldn't see what to do next, so I stopped."
        case .unreadable(let app): "I can't read \(app) right now, so I stopped."
        case .undecided: "I couldn't decide what to do next, so I stopped."
        case .tooManySteps: "That took too many steps, so I stopped."
        }
    }
}
