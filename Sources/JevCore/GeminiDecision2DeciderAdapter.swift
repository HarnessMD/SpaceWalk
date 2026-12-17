import Foundation

/// Hosted Google Gemini Decision 2 (`gemini-decision-2`) `Decider` adapter
/// (`research/12-gemini-decision-2.md`).
///
/// Sends ONE batched `POST /v1beta/decisions` request per step on the user's own Gemini API key,
/// sends text-only input blocks (`acceptsImages: false` while the Frames gate is active), frames
/// screen observations as untrusted via `DeciderPromptBuilder` (excluding `Observation.withheld`),
/// enforces `StepDecisions.isConsistent`, and tracks token spend ($0.10 / 1M input, $0 output).
public final class GeminiDecision2DeciderAdapter: Decider, Sendable {
    public let name = DeciderBackendID.geminiDecision2.rawValue
    /// `acceptsImages` stays `false` until the Phase 1 browser private-window Frames gate passes.
    public let capabilities = DeciderCapabilities(nativeMultiQuestion: true, acceptsImages: false, hosted: true)

    /// Maximum offered candidates so `candidates + 3` built-in options (`wait`, `ask_vision`, `done`)
    /// stays within Gemini's 255-option `choice` limit.
    private static let maxOfferedCandidates = 252
    /// Maximum offered typed spans so `spans + "none"` stays within Gemini's 255-option `choice` limit.
    private static let maxOfferedSpans = 254

    private let client: GeminiDecision2Client
    private let costTracker: HostedCostTracker?

    public init(
        client: GeminiDecision2Client,
        costTracker: HostedCostTracker? = nil
    ) {
        self.client = client
        self.costTracker = costTracker
    }

    public convenience init(
        apiKey: String,
        baseURL: URL = GeminiDecision2Client.defaultBaseURL,
        model: String = GeminiDecision2Client.defaultModel,
        timeout: TimeInterval = 2.5,
        costTracker: HostedCostTracker? = nil,
        transport: (any HTTPTransport)? = nil
    ) throws {
        let client = try GeminiDecision2Client(
            apiKey: apiKey,
            baseURL: baseURL,
            model: model,
            timeout: timeout,
            transport: transport
        )
        self.init(client: client, costTracker: costTracker)
    }

    public func decide(_ batch: DecisionBatch) async throws -> StepDecisions {
        if Task.isCancelled { throw DeciderError.cancelled }

        let stateValue = DeciderPromptBuilder.buildState(for: batch)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let stateData: Data
        do {
            stateData = try encoder.encode(stateValue)
        } catch {
            throw DeciderError.malformed("failed to serialize DecisionBatch state: \(error)")
        }
        let stateJSON = String(decoding: stateData, as: UTF8.self)

        let input: [GeminiDecisionTextBlock] = [
            GeminiDecisionTextBlock(text: DeciderPromptBuilder.Instructions.systemFraming),
            GeminiDecisionTextBlock(text: stateJSON),
        ]

        let questions = Self.buildQuestions(for: batch)
        let response = try await client.decide(input: input, questions: questions)
        if Task.isCancelled { throw DeciderError.cancelled }

        if let costTracker {
            await costTracker.recordUsage(
                backend: .geminiDecision2,
                inputTokens: response.usage.inputTokens,
                outputTokens: response.usage.outputTokens
            )
        }

        return try Self.decodeStepDecisions(from: response, batch: batch, backendName: name)
    }

    // MARK: Question construction & answer decoding

    static func buildQuestions(for batch: DecisionBatch) -> [String: GeminiDecisionQuestion] {
        var actionCriteria: [String: String] = [:]
        for c in batch.candidates.prefix(maxOfferedCandidates) {
            let labelNote = c.label.map { " (\($0))" } ?? ""
            actionCriteria[DeciderPromptBuilder.wireCandidateKey(c.id)] = "\(c.summary)\(labelNote)"
        }
        actionCriteria["wait"] = "Wait for more user speech or UI update"
        actionCriteria["ask_vision"] = "Request vision fallback because text observation is insufficient"
        if batch.lastResult != nil { actionCriteria["done"] = "User request is already finished" }

        let riskCriteria = DeciderPromptBuilder.riskLevelDescriptions.map(\.description)

        var q: [String: GeminiDecisionQuestion] = [
            DeciderPromptBuilder.QuestionName.forMe: .noul(
                instructions: DeciderPromptBuilder.Instructions.forMe
            ),
            DeciderPromptBuilder.QuestionName.requestComplete: .noul(
                instructions: DeciderPromptBuilder.Instructions.requestComplete
            ),
            DeciderPromptBuilder.QuestionName.action: .choice(
                instructions: DeciderPromptBuilder.Instructions.action,
                criteria: actionCriteria
            ),
            DeciderPromptBuilder.QuestionName.risk: .score(
                instructions: DeciderPromptBuilder.Instructions.risk,
                criteria: riskCriteria
            ),
            DeciderPromptBuilder.QuestionName.taskDone: .noul(
                instructions: DeciderPromptBuilder.Instructions.taskDone
            ),
        ]

        // Gemini `choice` questions require 2..255 options; omit `text_span` when no payload spans
        // exist so we never send a 1-option `{"none": ...}` question (`research/12` §3).
        if !batch.spans.payload.isEmpty {
            var spanCriteria: [String: String] = [
                DeciderPromptBuilder.spanNoneKey: "No typed text payload needed",
            ]
            for (idx, span) in batch.spans.payload.prefix(maxOfferedSpans).enumerated() {
                spanCriteria[DeciderPromptBuilder.wireSpanKey(idx)] = span.text
            }
            q[DeciderPromptBuilder.QuestionName.textSpan] = .choice(
                instructions: DeciderPromptBuilder.Instructions.textSpan,
                criteria: spanCriteria
            )
        }

        if batch.lastResult != nil {
            q[DeciderPromptBuilder.QuestionName.lastActionWorked] = .noul(
                instructions: DeciderPromptBuilder.Instructions.lastActionWorked
            )
        }

        return q
    }

    static func decodeStepDecisions(
        from response: GeminiDecisionResponse,
        batch: DecisionBatch,
        backendName: String
    ) throws -> StepDecisions {
        func requireNoul(_ name: String) throws -> BoolDecision {
            guard case .noul(let p, _)? = response.answersByName[name] else {
                throw DeciderError.malformed("missing noul answer '\(name)'")
            }
            return try DeciderPromptBuilder.decodeBool(probability: p, question: name)
        }

        let forMe = try requireNoul(DeciderPromptBuilder.QuestionName.forMe)
        let requestComplete = try requireNoul(DeciderPromptBuilder.QuestionName.requestComplete)

        guard case .choice(let actionKey, let actionProbs, let actionConfidence)? =
            response.answersByName[DeciderPromptBuilder.QuestionName.action] else {
            throw DeciderError.malformed("missing choice answer 'action'")
        }
        let action = try DeciderPromptBuilder.decodeAction(choiceKey: actionKey, batch: batch)
        let actionP = actionProbs[actionKey] ?? actionConfidence
        guard actionP.isFinite, actionP >= 0, actionP <= 1 else {
            throw DeciderError.malformed("invalid action probability \(actionP)")
        }

        let textSpan: String?
        if !batch.spans.payload.isEmpty {
            guard case .choice(let spanKey, _, _)? =
                response.answersByName[DeciderPromptBuilder.QuestionName.textSpan] else {
                throw DeciderError.malformed("missing choice answer 'text_span'")
            }
            textSpan = try DeciderPromptBuilder.decodeTextSpan(choiceKey: spanKey, batch: batch)
        } else {
            textSpan = nil
        }

        guard case .score(let riskScore, _, _)? =
            response.answersByName[DeciderPromptBuilder.QuestionName.risk] else {
            throw DeciderError.malformed("missing score answer 'risk'")
        }
        let risk = try DeciderPromptBuilder.decodeRisk(score: riskScore)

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
            latencyMs: response.latencyMs
        )

        guard step.isConsistent(with: batch) else {
            throw DeciderError.malformed("decoded gemini-decision-2 StepDecisions failed batch consistency check")
        }
        return step
    }
}

/// Checks a Google Gemini API key via `GET <baseURL>/models/gemini-decision-2` (sends only
/// `x-goog-api-key`; zero screen or user data).
public struct GeminiDecision2KeyValidator: HostedKeyValidating, Sendable {
    private let baseURL: URL
    private let model: String
    private let timeout: TimeInterval
    private let transport: (any HTTPTransport)?

    public init(
        baseURL: URL = GeminiDecision2Client.defaultBaseURL,
        model: String = GeminiDecision2Client.defaultModel,
        timeout: TimeInterval = 4,
        transport: (any HTTPTransport)? = nil
    ) {
        self.baseURL = baseURL
        self.model = model
        self.timeout = timeout
        self.transport = transport
    }

    public func validate(apiKey: String) async -> Bool {
        guard let client = try? GeminiDecision2Client(
            apiKey: apiKey,
            baseURL: baseURL,
            model: model,
            timeout: timeout,
            maxRetryDelayMs: 0,
            transport: transport
        ) else { return false }
        return await client.validateKey()
    }
}
