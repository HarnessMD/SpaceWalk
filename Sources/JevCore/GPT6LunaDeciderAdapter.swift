import Foundation

/// Hosted OpenAI `gpt-6-luna` Decisions API `Decider` adapter (`research/10` OPEN-9,
/// `research/11` §1 & §3).
///
/// Sends ONE batched `POST /v1/decisions` request per step on the user's own OpenAI key,
/// marks screen data as untrusted via `DeciderPromptBuilder`, enforces `StepDecisions.isConsistent`,
/// and records token spend against `HostedCostTracker` ($0.10 / 1M input, $0.50 / 1M output).
public final class GPT6LunaDeciderAdapter: Decider, Sendable {
    public let name = DeciderBackendID.gpt6Luna.rawValue
    /// `acceptsImages` stays `false` until the Phase 1 browser private-window Frames gate passes.
    public let capabilities = DeciderCapabilities(nativeMultiQuestion: true, acceptsImages: false, hosted: true)

    private let client: GPT6LunaClient
    private let costTracker: HostedCostTracker?

    public init(client: GPT6LunaClient, costTracker: HostedCostTracker? = nil) {
        self.client = client
        self.costTracker = costTracker
    }

    public convenience init(
        apiKey: String,
        baseURL: URL = GPT6LunaClient.defaultBaseURL,
        model: String = GPT6LunaClient.defaultModel,
        timeout: TimeInterval = 2.5,
        maxRetryDelayMs: Int = 1000,
        costTracker: HostedCostTracker? = nil,
        transport: (any HTTPTransport)? = nil
    ) throws {
        let client = try GPT6LunaClient(
            apiKey: apiKey,
            baseURL: baseURL,
            model: model,
            timeout: timeout,
            maxRetryDelayMs: maxRetryDelayMs,
            transport: transport
        )
        self.init(client: client, costTracker: costTracker)
    }

    public func decide(_ batch: DecisionBatch) async throws -> StepDecisions {
        if Task.isCancelled { throw DeciderError.cancelled }

        let state = DeciderPromptBuilder.buildState(for: batch)
        let input = [
            OpenAIDecisionMessage(
                role: "user",
                content: [
                    .inputText(DeciderPromptBuilder.Instructions.systemFraming),
                    .inputJSON(state),
                ]
            ),
        ]
        let questions = Self.buildQuestions(for: batch)
        let response = try await client.decide(input: input, questions: questions)

        if let costTracker {
            await costTracker.recordUsage(
                backend: .gpt6Luna,
                inputTokens: response.usage.inputTokens,
                outputTokens: response.usage.outputTokens
            )
        }

        return try Self.decodeStepDecisions(from: response, batch: batch, backendName: name)
    }

    // MARK: Request & response mapping

    static func buildQuestions(for batch: DecisionBatch) -> [OpenAIDecisionQuestion] {
        var qs: [OpenAIDecisionQuestion] = [
            .predicate(name: DeciderPromptBuilder.QuestionName.forMe, instructions: DeciderPromptBuilder.Instructions.forMe),
            .predicate(name: DeciderPromptBuilder.QuestionName.requestComplete, instructions: DeciderPromptBuilder.Instructions.requestComplete),
            .choice(
                name: DeciderPromptBuilder.QuestionName.action,
                instructions: DeciderPromptBuilder.Instructions.action,
                choices: DeciderPromptBuilder.actionOptions(for: batch).map {
                    OpenAIDecisionQuestion.ChoiceOption(value: $0.key, description: $0.description)
                }
            ),
        ]

        if !batch.spans.payload.isEmpty {
            qs.append(
                .choice(
                    name: DeciderPromptBuilder.QuestionName.textSpan,
                    instructions: DeciderPromptBuilder.Instructions.textSpan,
                    choices: DeciderPromptBuilder.spanOptions(for: batch).map {
                        OpenAIDecisionQuestion.ChoiceOption(value: $0.key, description: $0.description)
                    }
                )
            )
        }

        qs.append(
            .score(
                name: DeciderPromptBuilder.QuestionName.risk,
                instructions: DeciderPromptBuilder.Instructions.risk,
                levels: DeciderPromptBuilder.riskLevelDescriptions.enumerated().map { idx, item in
                    OpenAIDecisionQuestion.ScoreLevel(label: String(idx), description: item.description)
                }
            )
        )

        if batch.lastResult != nil {
            qs.append(
                .predicate(
                    name: DeciderPromptBuilder.QuestionName.lastActionWorked,
                    instructions: DeciderPromptBuilder.Instructions.lastActionWorked
                )
            )
        }

        qs.append(
            .predicate(
                name: DeciderPromptBuilder.QuestionName.taskDone,
                instructions: DeciderPromptBuilder.Instructions.taskDone
            )
        )
        return qs
    }

    static func decodeStepDecisions(
        from response: OpenAIDecisionResponse,
        batch: DecisionBatch,
        backendName: String
    ) throws -> StepDecisions {
        func requirePredicate(_ key: String) throws -> BoolDecision {
            guard case .predicate(let p)? = response.answersByName[key] else {
                throw DeciderError.malformed("missing predicate answer '\(key)'")
            }
            return try DeciderPromptBuilder.decodeBool(probability: p, question: key)
        }

        let forMe = try requirePredicate(DeciderPromptBuilder.QuestionName.forMe)
        let requestComplete = try requirePredicate(DeciderPromptBuilder.QuestionName.requestComplete)

        guard case .choice(let actionChoice, let actionProbs)? = response.answersByName[DeciderPromptBuilder.QuestionName.action] else {
            throw DeciderError.malformed("missing choice answer 'action'")
        }
        let action = try DeciderPromptBuilder.decodeAction(choiceKey: actionChoice, batch: batch)
        let actionP = actionProbs[actionChoice] ?? 0   // not said: not sure, so the step asks first
        guard actionP.isFinite, actionP >= 0, actionP <= 1 else {
            throw DeciderError.malformed("invalid action probability \(actionP)")
        }

        let textSpan: String?
        if !batch.spans.payload.isEmpty {
            guard case .choice(let spanKey, _)? = response.answersByName[DeciderPromptBuilder.QuestionName.textSpan] else {
                throw DeciderError.malformed("missing choice answer 'text_span'")
            }
            textSpan = try DeciderPromptBuilder.decodeTextSpan(choiceKey: spanKey, batch: batch)
        } else {
            textSpan = nil
        }

        guard case .score(let riskScore, _)? = response.answersByName[DeciderPromptBuilder.QuestionName.risk] else {
            throw DeciderError.malformed("missing score answer 'risk'")
        }
        let risk = try DeciderPromptBuilder.decodeRisk(score: riskScore)

        let lastActionWorked: BoolDecision? =
            batch.lastResult != nil ? try requirePredicate(DeciderPromptBuilder.QuestionName.lastActionWorked) : nil
        let taskDone = try requirePredicate(DeciderPromptBuilder.QuestionName.taskDone)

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
            usage: Usage(inputTokens: response.usage.inputTokens, outputTokens: response.usage.outputTokens)
        )

        guard step.isConsistent(with: batch) else {
            throw DeciderError.malformed("decoded gpt-6-luna StepDecisions failed batch consistency check")
        }
        return step
    }
}

/// Checks an OpenAI API key via `GET <baseURL>/models` (sends only the `Authorization` header;
/// zero screen or user data).
public struct GPT6LunaKeyValidator: HostedKeyValidating, Sendable {
    private let baseURL: URL
    private let timeout: TimeInterval
    private let transport: (any HTTPTransport)?

    public init(
        baseURL: URL = GPT6LunaClient.defaultBaseURL,
        timeout: TimeInterval = 4,
        transport: (any HTTPTransport)? = nil
    ) {
        self.baseURL = baseURL
        self.timeout = timeout
        self.transport = transport
    }

    public func validate(apiKey: String) async -> Bool {
        guard let client = try? GPT6LunaClient(
            apiKey: apiKey,
            baseURL: baseURL,
            timeout: timeout,
            maxRetryDelayMs: 0,
            transport: transport
        ) else { return false }
        return await client.validateKey()
    }
}

extension SwappableDecider {
    /// Standard SpaceWalk Phase 3 wiring: local Eos default + opt-in hosted TypeSafe Jev,
    /// OpenAI `gpt-6-luna`, and Google `gemini-decision-2` behind Keychain credentials, daily
    /// cost cap, and local audit log.
    public static func withHostedBackends(
        localDefault: any Decider,
        credentials: any CredentialStoring,
        costTracker: HostedCostTracker = HostedCostTracker(),
        auditLog: any DeciderAuditLogging = RecordingDeciderAuditLog(),
        hostedTimeoutMs: Int = 4000,
        jevEndpoint: JevEndpoint = .typesafe,
        jevTransport: (any HTTPTransport)? = nil,
        openAIBaseURL: URL = GPT6LunaClient.defaultBaseURL,
        openAITransport: (any HTTPTransport)? = nil,
        geminiBaseURL: URL = GeminiDecision2Client.defaultBaseURL,
        geminiTransport: (any HTTPTransport)? = nil
    ) -> SwappableDecider {
        let timeoutSec = Double(max(50, hostedTimeoutMs)) / 1000.0
        return SwappableDecider(
            localDefault: localDefault,
            hostedFactories: [
                .jev: { key, cost in
                    try JevDeciderAdapter(
                        apiKey: key,
                        endpoint: jevEndpoint,
                        timeout: timeoutSec,
                        costTracker: cost,
                        transport: jevTransport
                    )
                },
                .gpt6Luna: { key, cost in
                    try GPT6LunaDeciderAdapter(
                        apiKey: key,
                        baseURL: openAIBaseURL,
                        timeout: timeoutSec,
                        costTracker: cost,
                        transport: openAITransport
                    )
                },
                .geminiDecision2: { key, cost in
                    try GeminiDecision2DeciderAdapter(
                        apiKey: key,
                        baseURL: geminiBaseURL,
                        timeout: timeoutSec,
                        costTracker: cost,
                        transport: geminiTransport
                    )
                },
            ],
            keyValidators: [
                .jev: JevKeyValidator(endpoint: jevEndpoint, timeout: timeoutSec, transport: jevTransport),
                .gpt6Luna: GPT6LunaKeyValidator(baseURL: openAIBaseURL, timeout: timeoutSec, transport: openAITransport),
                .geminiDecision2: GeminiDecision2KeyValidator(baseURL: geminiBaseURL, timeout: timeoutSec, transport: geminiTransport),
            ],
            credentials: credentials,
            costTracker: costTracker,
            auditLog: auditLog,
            hostedTimeoutMs: hostedTimeoutMs
        )
    }
}
