import Foundation

/// Hosted TypeSafe Jev `Decider` adapter (`research/10` §5, `research/11` §1 & §3).
///
/// Reuses `jev-cua`'s existing `JevDeciding` / `JevClient` wire client (`POST /v1/systemone`),
/// answers every independent question about one `DecisionBatch` in a single batched call, marks
/// screen text as untrusted data via `DeciderPromptBuilder`, validates consistency against the
/// batch, and records token spend against `HostedCostTracker`.
public final class JevDeciderAdapter: Decider, Sendable {
    public let name = DeciderBackendID.jev.rawValue
    public let capabilities = DeciderCapabilities(nativeMultiQuestion: true, acceptsImages: false, hosted: true)

    private let client: any JevDeciding
    private let model: String?
    private let costTracker: HostedCostTracker?
    private let timeoutMs: Int

    public init(
        client: any JevDeciding,
        model: String? = nil,
        costTracker: HostedCostTracker? = nil,
        timeoutMs: Int = 2500
    ) {
        self.client = client
        self.model = model
        self.costTracker = costTracker
        self.timeoutMs = max(50, timeoutMs)
    }

    /// Creates a Jev adapter backed directly by `JevClient` using an explicit user-supplied API
    /// key (loaded from Keychain — never reading `.env` implicitly).
    public convenience init(
        apiKey: String,
        endpoint: JevEndpoint = .typesafe,
        timeout: TimeInterval = 2.5,
        maxRetryDelayMs: Int = 1000,
        costTracker: HostedCostTracker? = nil,
        transport: (any HTTPTransport)? = nil
    ) throws {
        let client = try JevClient(
            endpoint: endpoint,
            apiKey: apiKey,
            timeout: timeout,
            maxRetryDelayMs: maxRetryDelayMs,
            transport: transport
        )
        self.init(
            client: client,
            model: endpoint.model,
            costTracker: costTracker,
            timeoutMs: Int((timeout * 1000).rounded())
        )
    }

    public func decide(_ batch: DecisionBatch) async throws -> StepDecisions {
        if Task.isCancelled { throw DeciderError.cancelled }

        let state = DeciderPromptBuilder.buildState(for: batch)
        let questions = Self.buildQuestions(for: batch)

        let response: JevResponse
        do {
            response = try await client.systemOne(state: state, questions: questions, model: model)
        } catch let err as JevError {
            throw mapError(err)
        } catch is CancellationError {
            throw DeciderError.cancelled
        } catch {
            throw DeciderError.unavailable(String(describing: error))
        }

        if let costTracker {
            await costTracker.recordUsage(
                backend: .jev,
                inputTokens: response.usage.inputTokens,
                outputTokens: response.usage.outputTokens
            )
        }

        return try Self.decodeStepDecisions(from: response, batch: batch, backendName: name)
    }

    // MARK: Request & response mapping

    static func buildQuestions(for batch: DecisionBatch) -> [String: Question] {
        var qs: [String: Question] = [:]
        let framing = DeciderPromptBuilder.Instructions.systemFraming

        qs[DeciderPromptBuilder.QuestionName.forMe] = .noul(
            .string("\(framing) \(DeciderPromptBuilder.Instructions.forMe)")
        )
        qs[DeciderPromptBuilder.QuestionName.requestComplete] = .noul(
            .string("\(framing) \(DeciderPromptBuilder.Instructions.requestComplete)")
        )

        var actionCriteria: [String: JSONValue] = [:]
        for opt in DeciderPromptBuilder.actionOptions(for: batch) {
            actionCriteria[opt.key] = .string(opt.description)
        }
        qs[DeciderPromptBuilder.QuestionName.action] = .choice(
            .string("\(framing) \(DeciderPromptBuilder.Instructions.action)"),
            actionCriteria
        )

        if !batch.spans.payload.isEmpty {
            var spanCriteria: [String: JSONValue] = [:]
            for opt in DeciderPromptBuilder.spanOptions(for: batch) {
                spanCriteria[opt.key] = .string(opt.description)
            }
            qs[DeciderPromptBuilder.QuestionName.textSpan] = .choice(
                .string("\(framing) \(DeciderPromptBuilder.Instructions.textSpan)"),
                spanCriteria
            )
        }

        let riskLevels = DeciderPromptBuilder.riskLevelDescriptions.map { JSONValue.string($0.description) }
        qs[DeciderPromptBuilder.QuestionName.risk] = .score(
            .string("\(framing) \(DeciderPromptBuilder.Instructions.risk)"),
            riskLevels
        )

        if batch.lastResult != nil {
            qs[DeciderPromptBuilder.QuestionName.lastActionWorked] = .noul(
                .string("\(framing) \(DeciderPromptBuilder.Instructions.lastActionWorked)")
            )
        }

        qs[DeciderPromptBuilder.QuestionName.taskDone] = .noul(
            .string("\(framing) \(DeciderPromptBuilder.Instructions.taskDone)")
        )
        return qs
    }

    static func decodeStepDecisions(
        from response: JevResponse,
        batch: DecisionBatch,
        backendName: String
    ) throws -> StepDecisions {
        func requireNoul(_ key: String) throws -> BoolDecision {
            guard let p = response.answers[key]?.noul else {
                throw DeciderError.malformed("missing noul answer '\(key)'")
            }
            return try DeciderPromptBuilder.decodeBool(probability: p, question: key)
        }

        let forMe = try requireNoul(DeciderPromptBuilder.QuestionName.forMe)
        let requestComplete = try requireNoul(DeciderPromptBuilder.QuestionName.requestComplete)

        guard let actionAns = response.answers[DeciderPromptBuilder.QuestionName.action]?.choice else {
            throw DeciderError.malformed("missing choice answer 'action'")
        }
        let action = try DeciderPromptBuilder.decodeAction(choiceKey: actionAns.choice, batch: batch)
        let actionP = actionAns.probabilities[actionAns.choice] ?? actionAns.confidence
        guard actionP.isFinite, actionP >= 0, actionP <= 1 else {
            throw DeciderError.malformed("invalid action probability \(actionP)")
        }

        let textSpan: String?
        if !batch.spans.payload.isEmpty {
            guard let spanAns = response.answers[DeciderPromptBuilder.QuestionName.textSpan]?.choice else {
                throw DeciderError.malformed("missing choice answer 'text_span'")
            }
            textSpan = try DeciderPromptBuilder.decodeTextSpan(choiceKey: spanAns.choice, batch: batch)
        } else {
            textSpan = nil
        }

        guard let riskAns = response.answers[DeciderPromptBuilder.QuestionName.risk]?.score else {
            throw DeciderError.malformed("missing score answer 'risk'")
        }
        let risk = try DeciderPromptBuilder.decodeRisk(score: riskAns.score)

        let lastActionWorked: BoolDecision? =
            batch.lastResult != nil ? try requireNoul(DeciderPromptBuilder.QuestionName.lastActionWorked) : nil
        let taskDone = try requireNoul(DeciderPromptBuilder.QuestionName.taskDone)

        let step = StepDecisions(
            snapshotId: batch.snapshotId,
            intentEpoch: batch.intentEpoch,
            forMe: forMe,
            requestComplete: requestComplete,
            action: action,
            actionP: actionP,
            textSpan: textSpan,
            risk: risk,
            lastActionWorked: lastActionWorked,
            taskDone: taskDone,
            preparedNext: nil,
            backend: backendName,
            latencyMs: response.latencyMs,
            usage: response.usage
        )

        guard step.isConsistent(with: batch) else {
            throw DeciderError.malformed("decoded StepDecisions failed batch consistency check")
        }
        return step
    }

    private func mapError(_ error: JevError) -> DeciderError {
        switch error {
        case .cancelled:
            return .cancelled
        case .decoding(let msg):
            return .malformed(msg)
        case .malformed(let m):
            return .malformed(m.description)
        case .transport(let msg) where msg.contains("timed out") || msg.contains("-1001"):
            return .timedOut(afterMs: timeoutMs)
        default:
            return .unavailable(error.outageSummary)
        }
    }
}

/// Checks a TypeSafe Jev API key by calling `GET /v1/models` through `JevClient` (sends only
/// the `Authorization` header; zero screen or user data).
public struct JevKeyValidator: HostedKeyValidating, Sendable {
    private let endpoint: JevEndpoint
    private let timeout: TimeInterval
    private let transport: (any HTTPTransport)?

    public init(
        endpoint: JevEndpoint = .typesafe,
        timeout: TimeInterval = 4,
        transport: (any HTTPTransport)? = nil
    ) {
        self.endpoint = endpoint
        self.timeout = timeout
        self.transport = transport
    }

    public func validate(apiKey: String) async -> Bool {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        guard let client = try? JevClient(
            endpoint: endpoint,
            apiKey: trimmed,
            timeout: timeout,
            maxRetryDelayMs: 0,
            transport: transport
        ) else { return false }
        do {
            let models = try await client.listModels()
            return !models.isEmpty
        } catch {
            return false
        }
    }
}
