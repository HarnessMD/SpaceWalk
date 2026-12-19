import Foundation
import Synchronization

/// The session behind the panel's text field: each request runs through `TypedLoop`, and every step
/// through the real `ActionRunner`, whose gate, confirmation and takeover rules decide what happens.
///
/// The panel's host builds the runner, so the runner is attached afterwards, before the first request.
public actor TypedSession: Replanning {
    private nonisolated let lastAnswer = Mutex<String?>(nil)
    private let history: (any ActionHistory)?
    private let perception: any Perceiving
    private let decider: any Decider
    private let customInstructions: String
    private let limits: TypedLoop.Limits
    private let dryRun: @Sendable () -> Bool
    /// How the running request was started; the panel's sink and executor follow it.
    public nonisolated let mode = RequestMode()
    private let log: RunLog?
    private let onEvent: @Sendable (SessionEvent) -> Void
    private let apps: [Config.AppEntry]
    private let picker: (any CommandPicker)?
    private let localPlanner: (any Planner)?
    private let hardPlanner: HardPlanner?
    private nonisolated let loop = Mutex<TypedLoop?>(nil)
    private var current: Task<Void, Never>?
    private var requests = 0
    private var running: UUID?
    private nonisolated let attached = Mutex<ActionRunner?>(nil)

    /// - Parameters:
    ///   - apps: the apps installed on this Mac (see `TypedLoop`).
    ///   - dryRun: asked when a request starts, and kept for that request in `mode`. It stops nothing from being
    ///     sent by itself. The runner must have `RequestSink` and `RequestExecutor`, as `TypedPanel` gives it.
    ///   - log: gets each request, each decision, each step with its first input, and how the request ended. Never the user's words.
    ///   - onEvent: gets `.executed` for every step and a `.notice` when a request ends without
    ///     being done. The runner sends its own events.
    ///   - picker, localPlanner: the trained on-device models (`TypedLoop`). Nil keeps today's path.
    public init(perception: any Perceiving, decider: any Decider, customInstructions: String = "", limits: TypedLoop.Limits = TypedLoop.Limits(), apps: [Config.AppEntry] = [], dryRun: @autoclosure @escaping @Sendable () -> Bool = false, log: RunLog? = nil,
                picker: (any CommandPicker)? = nil, localPlanner: (any Planner)? = nil, hardPlanner: HardPlanner? = nil, history: (any ActionHistory)? = nil, onEvent: @escaping @Sendable (SessionEvent) -> Void = { _ in }) {
        self.history = history
        self.log = log
        self.picker = picker; self.localPlanner = localPlanner; self.hardPlanner = hardPlanner
        self.perception = perception; self.decider = log.map { LoggedDecider(inner: decider, log: $0) } ?? decider; self.customInstructions = customInstructions; self.limits = limits; self.apps = apps; self.dryRun = dryRun; self.onEvent = onEvent
    }

    public nonisolated func attach(_ runner: ActionRunner) {
        let onEvent = onEvent, mode = mode, log = log, history = history
        let made = TypedLoop(perception: perception, decider: EverydayDecider(inner: decider), customInstructions: customInstructions, limits: limits, apps: apps, dryRun: mode.isDryRun, log: log, notice: { [weak self] message in
            if !message.hasPrefix("Failed:") { self?.lastAnswer.withLock { $0 = message } }
            onEvent(.notice(message))
        }, stage: { onEvent(.stage($0)) }, checklist: { onEvent(.plan($0)) }, mark: { await runner.mark }, app: { await runner.taskApp }, picker: picker, localPlanner: localPlanner, hardPlanner: hardPlanner) { pick in
            let id = Ident.make("d"), at = Mono.now(), timeline = RequestTimeline.current
            // Named the moment it is picked: the runner's own look and the cursor's travel come after.
            onEvent(.stage(pick.candidate.plainWords))
            // Opening an app or choosing a menu command moves no cursor: say it, and leave time to read it.
            if mode.isDryRun, pick.candidate.targetElementId == nil {
                onEvent(.agentCursor(AgentCursorState(.acting, label: pick.candidate.plainWords)))
                try? await Task.sleep(for: .milliseconds(Self.dryRunShowMs))
            }
            let speech = SpeechTiming.current
            mode.stepBegins { [dry = mode.isDryRun] first in
                timeline?.mark(.action, at: first.at)
                if !dry, let log { speech?.input(log, at: first.at) }
                // since_last_step_ms has the whole gap between two steps in it: the wait, the look and the decision.
                log?.log("first_input", ["since_last_step_ms": pick.lastStepEnded.map { .number((first.at - $0) * 1000) } ?? .null,
                                         "trigger": .string(pick.trigger.kind.rawValue), "since_trigger_ms": .number((first.at - pick.trigger.at) * 1000),
                                         "since_decision_ms": .number((first.at - at) * 1000), "kind": .string(pick.candidate.action.kind),
                                         "asked": .bool(first.asked), "dry_run": .bool(dry)])
            }
            defer { mode.stepEnds() }
            if !mode.isDryRun { await history?.prepare(pick.candidate.action, on: pick.observation) }
            let change = SettingChange()
            var outcome = await SettingChange.$current.withValue(change) {
                await GatedExecutor(runner: runner, span: { _ in pick.span })
                    .execute(pick.candidate, observation: pick.observation, riskHigh: pick.riskHigh, unsure: pick.unsure, since: pick.mark)
            }
            if !mode.isDryRun { await history?.finish(pick.candidate.action, result: outcome, change: change) }
            outcome.result.dispatchId = id; outcome.verification.dispatchId = id
            // `detail` is a sentence of ours. What was read back (`observed`) can hold the typed text, so it stays out.
            if pick.hard {
                log?.log("typed_step", ["id": .string(pick.candidate.action.kind), "status": .string(outcome.result.status.rawValue),
                                        "check": .string(outcome.verification.outcome.rawValue), "ms": .number((Mono.now() - at) * 1000)])
            } else {
                log?.log("typed_step", ["action": log?.text(LoggedDecider.label(pick.candidate, on: pick.observation)) ?? .null, "status": .string(outcome.result.status.rawValue),
                                    "detail": LoggedDecider.isNamedFromPixels(pick.candidate, on: pick.observation) ? .null : log?.text(outcome.result.detail) ?? .null, "check": .string(outcome.verification.outcome.rawValue),
                                    "unsure": .bool(pick.unsure), "ms": .number((Mono.now() - at) * 1000)])
            }
            // A hosted miss belongs to the ladder. Only its final failure reaches the panel.
            if pick.hard, outcome.result.status == .failed { return outcome }
            onEvent(.executed(LedgerEntry(dispatchId: id, utteranceId: "typed", revision: 1, snapshotId: pick.observation.snapshotId, candidateId: pick.candidate.id,
                                          dispatchedAt: at, status: outcome.result.status), outcome))
            return outcome
        }
        attached.withLock { $0 = runner }
        loop.withLock { $0 = made }
    }

    public func replan(_ instruction: String) async {
        let input = SpeechTiming.current?.start ?? RequestTiming.submitted ?? Mono.now()
        log?.log("request", ["chars": .number(Double(instruction.count)), "dry_run": .bool(dryRun())])
        if let command = RecoveryCommand.parse(instruction), let history, let runner = attached.withLock({ $0 }) {
            let interrupted = running
            if command == .stop {
                current?.cancel()
                await runner.stop()
                log?.log("request_end", ["end": .string("cancelled"), "why": .string("stop")])
                onEvent(.notice("Stopped."))
                return
            }
            if interrupted != nil {
                current?.cancel()
                await runner.interruptForRecovery()
            }
            let mark = await runner.mark
            await begin(input) { [weak self, mode, onEvent] loop in
                if mode.isDryRun { return .shown([command.dryRunLabel]) }
                guard await runner.mark == mark, !Task.isCancelled else { return .cancelled }
                switch command {
                case .showAgain:
                    onEvent(.notice(self?.lastAnswer.withLock { $0 } ?? "No answer to show yet."))
                    return .done
                case .retry, .carryOn, .more: return await loop.followUp(command, input: input)
                default: break
                }
                guard let message = await history.recover(command, interrupted: interrupted, runner: runner, mark: mark) else {
                    guard await runner.mark == mark, !Task.isCancelled else { return .cancelled }
                    switch command {
                    case .undo(1): return await loop.start("undo", input: input)
                    case .back: return await loop.start("go back", input: input)
                    default: return .cancelled
                    }
                }
                onEvent(.notice(message))
                return .done
            }
            return
        }
        await begin(input) { await $0.start(instruction, input: input) }
    }
    public func continueTask() async {
        let input = SpeechTiming.current?.start ?? RequestTiming.submitted ?? Mono.now()
        log?.log("request", ["resumed": .bool(true), "dry_run": .bool(dryRun())])
        await begin(input) { await $0.resume(input: input) }
    }

    /// One request at a time: the one before is told to stop, and its step in flight ends first.
    private func begin(_ input: Double, _ work: @escaping @Sendable (TypedLoop) async -> TypedLoop.End) async {
        guard let loop = loop.withLock({ $0 }) else { return }
        // The voice loop started one when the key came up or the phrase ended. A typed request starts its own here.
        let heard = RequestTimeline.current
        let timeline = heard?.take() == true ? heard! : RequestTimeline(origin: input, source: .typed)
        requests += 1
        let mine = requests
        await loop.stop()
        await current?.value
        guard mine == requests else { return }
        mode.set(dryRun: dryRun())
        let request = UUID()
        running = request
        defer { if running == request { running = nil } }
        let task = Task { [onEvent, log, dry = mode.isDryRun] in
            let answer = BrainDisplay.AnswerFlag()
            let end = await RequestTimeline.$current.withValue(timeline) {
                await BrainDisplay.$answered.withValue(answer) {
                    await HistoryScope.$request.withValue(request) { await work(loop) }
                }
            }
            let token = Self.token(for: end), why = Self.why(for: end, noted: timeline.why)
            log?.log("request_end", ["end": .string(token), "why": why.map(JSONValue.string) ?? .null])
            log?.log("timeline", timeline.fields(end: token, why: why, dryRun: dry))
            // A request that a newer one replaced says nothing: its "Stopped." would stay on the new one.
            if case .cancelled = end, self.requests != mine { return }
            if end == .notChecked, answer.shown { return }
            if let sentence = Self.sentence(for: end) {
                switch end {
                case .shown, .alreadyOpen, .notChecked, .skipped, .cancelled: onEvent(.notice(sentence))
                default: onEvent(.notice("Failed: " + sentence.split(whereSeparator: { $0.isNewline }).joined(separator: " ")))
                }
            }
        }
        current = task
        await task.value
    }

    static let dryRunShowMs = 900

    /// The end's name for the log, without the sentence or the steps: those can quote the screen.
    static func token(for end: TypedLoop.End) -> String {
        switch end {
        case .shown(let steps): "shown \(steps.count)"
        case .skipped: "destination_unchecked"
        case .missingTarget: "missing_target"
        case .failed: "failed"
        case .unreadable: "unreadable"
        case .blocked: "blocked"
        case .closeUnavailable: "close_unavailable"
        default: "\(end)"
        }
    }

    /// Which guard ended a request that was not done, as `name` or `name:value`: the one the loop or the runner
    /// noted, else the end's own name. A token of ours, never the user's words. Nil for a request that was done.
    static func why(for end: TypedLoop.End, noted: String?) -> String? {
        switch end {
        case .done: nil
        case .shown: "dry_run"
        case .alreadyOpen: "already_open"
        case .cancelled: noted ?? "cancelled"
        case .notForMe: noted ?? "not_for_me"
        case .needsVision: noted ?? "ask_vision"
        case .tooManySteps: noted ?? "step_limit"
        case .tooSlow: noted ?? "hosted_timeout"
        case .timedOut: noted ?? "request_limit:30000"
        case .missingTarget: noted ?? "wait_limit:target_missing"
        default: noted ?? token(for: end)
        }
    }

    /// What the panel says about a request that did not get done. Nil when there is nothing to add: it is
    /// done or the failed step has said why.
    static func sentence(for end: TypedLoop.End) -> String? {
        switch end {
        case .done, .failed: nil
        case .cancelled: "Stopped."
        case .shown(let steps): "Dry run, nothing was sent. " + steps.enumerated().map { "\($0.offset + 1). \($0.element)." }.joined(separator: " ")
        case .alreadyOpen: "It's already open."
        case .closeUnavailable(let reason): reason
        case .notChecked: "Not checked."
        case .skipped(let step): "Done, not checked. Didn’t run: " + step
        case .unchanged: "Nothing changed on screen, so I stopped."
        case .notForMe: "I didn't take that as a request, so nothing was done."
        case .needsVision: "I couldn't find what I need on screen, so I stopped."
        case .stuck: "I couldn't see what to do next, so I stopped."
        case .repeated: "I was about to do the same step again, so I stopped."
        case .unreadable(let app): "I can't read \(app) right now, so I stopped."
        case .blocked(let app): "\(app) is on the blocked list, so SpaceWalk doesn't click or type in it. Nothing was done."
        case .timedOut: "The request took longer than 30 seconds."
        case .missingTarget(let name): "Couldn't find \(name)."
        case .tooSlow: "the model didn't answer. Try again."
        case .undecided: "I couldn't decide what to do next, so I stopped."
        case .tooManySteps: "That took too many steps, so I stopped."
        }
    }
}

/// Writes what a decision was and how long it took. Without it a typed request left no trace, so a log
/// could not tell "never asked" from "asked and refused".
struct LoggedDecider: Decider {
    let inner: any Decider
    let log: RunLog
    var name: String { inner.name }
    var capabilities: DeciderCapabilities { inner.capabilities }

    /// The chosen action without the user's words: what is typed, searched for or opened as an address comes from them.
    /// A name read from the screen stays out too.
    static func label(_ c: Candidate, on o: Observation) -> String {
        if isNamedFromPixels(c, on: o) { return "\(c.action.kind) on a control named from the screen" }
        return switch c.action {
        case .appleMusicSearch: "Search Apple Music"
        case .spotifySearch: c.spotifyControl == nil ? "Search Spotify" : c.plainWords
        case .openFolder: "Open Finder folder"
        case .openFile: "Find a document"
        case .typeText: "Type text"
        case .webSearch(_, _, let site): "Search \(site)"
        case .openSite: "Open a website"
        default: c.humanLabel
        }
    }

    static func isNamedFromPixels(_ c: Candidate, on o: Observation) -> Bool {
        o.elements.contains { $0.id == c.targetElementId && $0.fromPixels == true }
    }

    func decide(_ batch: DecisionBatch) async throws -> StepDecisions {
        let began = Mono.now()
        func note(_ outcome: String, _ more: [String: JSONValue] = [:]) {
            log.recordDecision("typed_" + outcome)
            log.log("typed_decision", more.merging([
                "outcome": .string(outcome), "ms": .number((Mono.now() - began) * 1000),
                "candidates": .number(Double(batch.candidates.count)), "elements": .number(Double(batch.observation.elements.count)),
                "app": .string(batch.observation.app.bundleId), "offered": .object(Dictionary(batch.candidates.map { ($0.action.kind, 1.0) }, uniquingKeysWith: +).mapValues { .number($0) }),
            ]) { a, _ in a })
        }
        do {
            let answer = try await inner.decide(batch)
            try Task.checkCancellation()
            SpeechTiming.current?.decision(log, at: Mono.now())
            let outcome = switch answer.action {
            case .candidate: "candidate"
            case .done: "done"
            case .wait: "wait"
            case .askVision: "ask_vision"
            }
            var picked: [String: JSONValue] = [:]
            if case .candidate(let id) = answer.action, let chosen = batch.candidates.first(where: { $0.id == id }) { picked["action"] = log.text(Self.label(chosen, on: batch.observation)) }
            if let used = answer.usage { picked["input_tokens"] = .number(Double(used.inputTokens)); picked["output_tokens"] = .number(Double(used.outputTokens)) }
            note(outcome, picked.merging(["backend": .string(answer.backend), "for_me": .bool(answer.forMe.value), "task_done": .bool(answer.taskDone.value), "p": .number(answer.actionP)]) { a, _ in a })
            return answer
        } catch {
            let why = switch error as? DeciderError {
            case .unavailable: "unavailable"
            case .timedOut(let ms): "timed out after \(ms) ms"
            case .malformed: "malformed"
            case .cancelled: "cancelled"
            case nil: String(describing: type(of: error))
            }
            note("error", ["error": .string(why)])
            throw error
        }
    }
}
