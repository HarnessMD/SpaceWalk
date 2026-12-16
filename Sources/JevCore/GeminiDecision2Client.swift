import Foundation

// Native Swift wire client for Google's Gemini Decisions API
// (`POST https://generativelanguage.googleapis.com/v1beta/decisions`, model `gemini-decision-2`;
// `research/12-gemini-decision-2.md`).
// Evaluates 1..1,000 independent questions (`noul`, `choice`, `score`) over shared text `input`
// in one prefill pass with zero output tokens, using injectable `HTTPTransport` so tests replay
// recorded HTTP responses with zero live calls.

// MARK: - Wire types

public struct GeminiDecisionTextBlock: Encodable, Sendable, Equatable {
    public let type: String = "text"
    public var text: String

    public init(text: String) {
        self.text = text
    }
}

public enum GeminiDecisionQuestion: Encodable, Sendable, Equatable {
    case noul(instructions: String)
    case choice(instructions: String, criteria: [String: String])
    case score(instructions: String, criteria: [String])

    private enum CodingKeys: String, CodingKey {
        case type, instructions, criteria
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .noul(let instructions):
            try c.encode("noul", forKey: .type)
            try c.encode(instructions, forKey: .instructions)
        case .choice(let instructions, let criteria):
            try c.encode("choice", forKey: .type)
            try c.encode(instructions, forKey: .instructions)
            try c.encode(criteria, forKey: .criteria)
        case .score(let instructions, let criteria):
            try c.encode("score", forKey: .type)
            try c.encode(instructions, forKey: .instructions)
            try c.encode(criteria, forKey: .criteria)
        }
    }
}

public struct GeminiDecisionRequest: Encodable, Sendable, Equatable {
    public var model: String
    public var input: [GeminiDecisionTextBlock]
    public var questions: [String: GeminiDecisionQuestion]

    public init(
        model: String = GeminiDecision2Client.defaultModel,
        input: [GeminiDecisionTextBlock],
        questions: [String: GeminiDecisionQuestion]
    ) {
        self.model = model
        self.input = input
        self.questions = questions
    }
}

public struct GeminiDecisionUsage: Decodable, Sendable, Equatable {
    public var inputTokens: Int
    public var outputTokens: Int

    public init(inputTokens: Int = 0, outputTokens: Int = 0) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
    }

    private enum CodingKeys: String, CodingKey {
        case totalInputTokens = "total_input_tokens"
        case totalOutputTokens = "total_output_tokens"
        case inputTokens = "input_tokens"
        case outputTokens = "output_tokens"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        inputTokens = try c.decodeIfPresent(Int.self, forKey: .totalInputTokens)
            ?? c.decodeIfPresent(Int.self, forKey: .inputTokens)
            ?? 0
        outputTokens = try c.decodeIfPresent(Int.self, forKey: .totalOutputTokens)
            ?? c.decodeIfPresent(Int.self, forKey: .outputTokens)
            ?? 0
    }
}

public enum GeminiDecisionAnswerPayload: Sendable, Equatable {
    case noul(probability: Double, confidence: Double)
    case choice(value: String, probabilities: [String: Double], confidence: Double)
    case score(value: Double, probabilities: [String: Double], confidence: Double)
}

public struct GeminiDecisionResponse: Sendable, Equatable {
    public var model: String
    public var answersByName: [String: GeminiDecisionAnswerPayload]
    public var usage: GeminiDecisionUsage
    public var latencyMs: Double
}

// MARK: - Client

/// Direct HTTPS client for Google's Gemini Decisions API (`POST /v1beta/decisions`) on the user's
/// own Gemini API key (`x-goog-api-key` header; never sent in URL query strings or written to logs).
public final class GeminiDecision2Client: Sendable {
    public static let defaultBaseURL = URL(string: "https://generativelanguage.googleapis.com/v1beta")!
    public static let defaultModel = "gemini-decision-2"
    public static let maxQuestionsPerBatch = 1000
    public static let minChoiceOptions = 2
    public static let maxChoiceOptions = 255
    public static let minScoreLevels = 2
    public static let maxScoreLevels = 255

    private static let safetyErrorCodes: Set<String> = [
        "safety",
        "prohibited_content",
        "blocklist",
        "image_safety",
        "content_blocked",
    ]

    public let baseURL: URL
    public let model: String
    private let apiKey: String
    private let transport: any HTTPTransport
    private let maxRetryDelayMs: Int

    public init(
        apiKey: String,
        baseURL: URL = GeminiDecision2Client.defaultBaseURL,
        model: String = GeminiDecision2Client.defaultModel,
        timeout: TimeInterval = 2.5,
        maxRetryDelayMs: Int = 1000,
        transport: (any HTTPTransport)? = nil
    ) throws {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw DeciderError.unavailable("Google Gemini API key is empty")
        }
        guard baseURL.scheme?.lowercased() == "https" else {
            throw DeciderError.unavailable("Gemini Decisions baseURL must use https")
        }
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else {
            throw DeciderError.malformed("model name cannot be empty")
        }
        self.apiKey = trimmed
        self.baseURL = baseURL
        self.model = trimmedModel
        self.maxRetryDelayMs = max(0, maxRetryDelayMs)
        self.transport = transport ?? URLSessionHTTPTransport(timeout: timeout, userAgent: "spacewalk/0.1")
    }

    /// Sends one batched `POST /v1beta/decisions` request and validates every returned answer.
    public func decide(
        input: [GeminiDecisionTextBlock],
        questions: [String: GeminiDecisionQuestion]
    ) async throws -> GeminiDecisionResponse {
        try Self.validateQuestions(questions)

        let reqBody = GeminiDecisionRequest(model: model, input: input, questions: questions)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let payload: Data
        do {
            payload = try encoder.encode(reqBody)
        } catch {
            throw DeciderError.malformed("failed to encode Gemini Decisions request: \(error)")
        }

        var attempt = 0
        while true {
            if Task.isCancelled { throw DeciderError.cancelled }
            attempt += 1
            let t0 = Mono.now()
            let (data, http) = try await post(path: "decisions", body: payload)
            let latencyMs = (Mono.now() - t0) * 1000

            switch http.statusCode {
            case 200..<300:
                return try Self.decodeAndValidate(
                    data: data,
                    questions: questions,
                    model: model,
                    latencyMs: latencyMs
                )
            case 429, 503:
                let retryMs = Self.retryAfterMs(http)
                guard attempt == 1, !Task.isCancelled, maxRetryDelayMs > 0 else {
                    throw DeciderError.unavailable(
                        http.statusCode == 429 ? "Google Gemini rate limited (HTTP 429)" : "Google Gemini unavailable (HTTP 503)"
                    )
                }
                let delay = min(retryMs ?? 500, maxRetryDelayMs)
                try? await Task.sleep(for: .milliseconds(delay))
                if Task.isCancelled { throw DeciderError.cancelled }
                continue
            case 400:
                if let safetyCode = Self.extractSafetyErrorCode(from: data) {
                    throw DeciderError.malformed("Gemini safety filter blocked request (\(safetyCode))")
                }
                throw DeciderError.unavailable("Google Gemini Decisions HTTP 400")
            case 401, 403:
                throw DeciderError.unavailable("Google Gemini API key rejected (HTTP \(http.statusCode))")
            default:
                throw DeciderError.unavailable("Google Gemini Decisions HTTP \(http.statusCode)")
            }
        }
    }

    /// Validates the API key via `GET <baseURL>/models/<model>`, sending only `x-goog-api-key`
    /// and zero screen or user data.
    public func validateKey() async -> Bool {
        let url = baseURL.appendingPathComponent("models").appendingPathComponent(model)
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        do {
            let (data, http) = try await transport.send(req)
            guard (200..<300).contains(http.statusCode) else { return false }
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
            return obj["name"] != nil || obj["models"] != nil
        } catch {
            return false
        }
    }

    // MARK: Request & response validation

    private static func validateQuestions(_ questions: [String: GeminiDecisionQuestion]) throws {
        guard !questions.isEmpty, questions.count <= maxQuestionsPerBatch else {
            throw DeciderError.malformed("question count \(questions.count) outside 1...\(maxQuestionsPerBatch)")
        }
        for (key, question) in questions {
            guard !key.isEmpty, key.count <= 64,
                  key.unicodeScalars.allSatisfy({
                      ($0.value >= 48 && $0.value <= 57)
                      || ($0.value >= 65 && $0.value <= 90)
                      || ($0.value >= 97 && $0.value <= 122)
                      || $0 == "_" || $0 == "-"
                  }) else {
                throw DeciderError.malformed("invalid Gemini question key '\(key)'")
            }
            switch question {
            case .noul(let instructions):
                guard !instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw DeciderError.malformed("empty instructions for '\(key)'")
                }
            case .choice(let instructions, let criteria):
                guard !instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw DeciderError.malformed("empty instructions for '\(key)'")
                }
                guard criteria.count >= minChoiceOptions, criteria.count <= maxChoiceOptions else {
                    throw DeciderError.malformed(
                        "choice count \(criteria.count) for '\(key)' outside \(minChoiceOptions)...\(maxChoiceOptions)"
                    )
                }
                for optKey in criteria.keys {
                    guard isValidOptionKey(optKey) else {
                        throw DeciderError.malformed("invalid choice option key for '\(key)'")
                    }
                }
            case .score(let instructions, let criteria):
                guard !instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw DeciderError.malformed("empty instructions for '\(key)'")
                }
                guard criteria.count >= minScoreLevels, criteria.count <= maxScoreLevels,
                      criteria.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                    throw DeciderError.malformed(
                        "score level count \(criteria.count) for '\(key)' invalid"
                    )
                }
            }
        }
    }

    private static func isValidOptionKey(_ key: String) -> Bool {
        guard !key.isEmpty, key.count <= 128, key.utf8.count <= 512 else { return false }
        if key.first == " " || key.last == " " { return false }
        return key.unicodeScalars.allSatisfy { scalar in
            if scalar == " " { return true }
            if CharacterSet.controlCharacters.contains(scalar) { return false }
            if CharacterSet.whitespacesAndNewlines.contains(scalar) { return false }
            return true
        }
    }

    private struct RawErrorEnvelope: Decodable {
        struct Detail: Decodable {
            let code: String?
            let status: String?
        }
        let error: Detail?
    }

    private static func extractSafetyErrorCode(from data: Data) -> String? {
        guard let env = try? JSONDecoder().decode(RawErrorEnvelope.self, from: data),
              let rawCode = env.error?.code?.lowercased(),
              safetyErrorCodes.contains(rawCode) else {
            return nil
        }
        return rawCode
    }

    private struct RawResponse: Decodable {
        let answers: [String: RawAnswer]
        let usage: GeminiDecisionUsage?
    }

    private struct RawAnswer: Decodable {
        let type: String?
        let noul: Double?
        let choice: String?
        let score: Double?
        let confidence: Double?
        let probabilities: [String: Double]?
    }

    static func decodeAndValidate(
        data: Data,
        questions: [String: GeminiDecisionQuestion],
        model: String,
        latencyMs: Double
    ) throws -> GeminiDecisionResponse {
        if let safetyCode = extractSafetyErrorCode(from: data) {
            throw DeciderError.malformed("Gemini safety filter blocked request (\(safetyCode))")
        }
        let raw: RawResponse
        do {
            raw = try JSONDecoder().decode(RawResponse.self, from: data)
        } catch {
            throw DeciderError.malformed("invalid Gemini Decisions JSON: \(error)")
        }

        func isUnit(_ v: Double) -> Bool { v.isFinite && v >= 0 && v <= 1 }

        var validated: [String: GeminiDecisionAnswerPayload] = [:]
        for (name, question) in questions {
            guard let ans = raw.answers[name] else {
                throw DeciderError.malformed("missing answer for '\(name)'")
            }

            switch question {
            case .noul:
                guard ans.type == nil || ans.type == "noul",
                      let p = ans.noul, isUnit(p) else {
                    throw DeciderError.malformed("invalid noul answer for '\(name)'")
                }
                let conf = ans.confidence ?? max(p, 1.0 - p)
                guard isUnit(conf) else {
                    throw DeciderError.malformed("invalid noul confidence for '\(name)'")
                }
                validated[name] = .noul(probability: p, confidence: conf)

            case .choice(_, let criteria):
                guard ans.type == nil || ans.type == "choice",
                      let chosen = ans.choice else {
                    throw DeciderError.malformed("missing choice value for '\(name)'")
                }
                let allowed = Set(criteria.keys)
                guard allowed.contains(chosen) else {
                    throw DeciderError.malformed("choice '\(chosen)' for '\(name)' is not an offered option")
                }
                let probs = ans.probabilities ?? [:]
                guard probs.values.allSatisfy(isUnit) else {
                    throw DeciderError.malformed("choice probability out of range for '\(name)'")
                }
                guard Set(probs.keys).isSubset(of: allowed) else {
                    throw DeciderError.malformed("unknown probability key for '\(name)'")
                }
                let conf = ans.confidence ?? probs[chosen] ?? 0
                guard isUnit(conf) else {
                    throw DeciderError.malformed("invalid choice confidence for '\(name)'")
                }
                validated[name] = .choice(value: chosen, probabilities: probs, confidence: conf)

            case .score(_, let criteria):
                let maxLevel = Double(max(1, criteria.count - 1))
                guard ans.type == nil || ans.type == "score",
                      let s = ans.score, s.isFinite, s >= 0, s <= maxLevel + 0.05 else {
                    throw DeciderError.malformed("invalid score answer for '\(name)'")
                }
                let probs = ans.probabilities ?? [:]
                guard probs.values.allSatisfy(isUnit) else {
                    throw DeciderError.malformed("score probability out of range for '\(name)'")
                }
                let conf = ans.confidence ?? (probs.values.max() ?? 1.0)
                guard isUnit(conf) else {
                    throw DeciderError.malformed("invalid score confidence for '\(name)'")
                }
                validated[name] = .score(value: s, probabilities: probs, confidence: conf)
            }
        }

        return GeminiDecisionResponse(
            model: model,
            answersByName: validated,
            usage: raw.usage ?? GeminiDecisionUsage(),
            latencyMs: latencyMs
        )
    }

    // MARK: HTTP helpers

    private func post(path: String, body: Data) async throws -> (Data, HTTPURLResponse) {
        var req = URLRequest(url: baseURL.appendingPathComponent(path))
        req.httpMethod = "POST"
        req.httpBody = body
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        do {
            return try await transport.send(req)
        } catch HTTPTransportError.cancelled {
            throw DeciderError.cancelled
        } catch HTTPTransportError.timedOut(let ms) {
            throw DeciderError.timedOut(afterMs: ms)
        } catch let err as HTTPTransportError {
            throw DeciderError.unavailable(err.description)
        } catch is CancellationError {
            throw DeciderError.cancelled
        } catch {
            throw DeciderError.unavailable(String(describing: error))
        }
    }

    private static func retryAfterMs(_ http: HTTPURLResponse) -> Int? {
        if let ms = http.value(forHTTPHeaderField: "retry-after-ms"), let v = Int(ms) { return v }
        if let s = http.value(forHTTPHeaderField: "Retry-After"), let v = Double(s) { return Int(v * 1000) }
        return nil
    }
}
