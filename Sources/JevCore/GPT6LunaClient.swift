import Foundation

// Native Swift wire client for OpenAI's Decisions API (`POST /v1/decisions`, model `gpt-6-luna`).
// Supports one batched call of up to 400 typed questions (`predicate`, `choice`, `score`) over
// shared `input` (`input_text`, `input_json`), using injectable `HTTPTransport` so tests replay
// recorded HTTP responses with zero live API calls.

// MARK: - Wire types

public struct OpenAIDecisionQuestion: Encodable, Sendable, Equatable {
    public enum Kind: String, Encodable, Sendable, Equatable {
        case predicate
        case choice
        case score
    }

    public struct ChoiceOption: Encodable, Sendable, Equatable {
        public var value: String
        public var description: String?
        public init(value: String, description: String? = nil) {
            self.value = value
            self.description = description
        }
    }

    public struct ScoreLevel: Encodable, Sendable, Equatable {
        public var label: String
        public var description: String
        public init(label: String, description: String) {
            self.label = label
            self.description = description
        }
    }

    public var name: String
    public var type: Kind
    public var instructions: String
    public var choices: [ChoiceOption]?
    public var levels: [ScoreLevel]?

    public static func predicate(name: String, instructions: String) -> OpenAIDecisionQuestion {
        OpenAIDecisionQuestion(name: name, type: .predicate, instructions: instructions, choices: nil, levels: nil)
    }

    public static func choice(name: String, instructions: String, choices: [ChoiceOption]) -> OpenAIDecisionQuestion {
        OpenAIDecisionQuestion(name: name, type: .choice, instructions: instructions, choices: choices, levels: nil)
    }

    public static func score(name: String, instructions: String, levels: [ScoreLevel]) -> OpenAIDecisionQuestion {
        OpenAIDecisionQuestion(name: name, type: .score, instructions: instructions, choices: nil, levels: levels)
    }
}

public struct OpenAIDecisionInputPart: Encodable, Sendable, Equatable {
    public var type: String
    public var text: String?
    public var data: JSONValue?

    public static func inputText(_ text: String) -> OpenAIDecisionInputPart {
        OpenAIDecisionInputPart(type: "input_text", text: text, data: nil)
    }

    public static func inputJSON(_ data: JSONValue) -> OpenAIDecisionInputPart {
        OpenAIDecisionInputPart(type: "input_json", text: nil, data: data)
    }
}

public struct OpenAIDecisionMessage: Encodable, Sendable, Equatable {
    public var role: String
    public var content: [OpenAIDecisionInputPart]

    public init(role: String = "user", content: [OpenAIDecisionInputPart]) {
        self.role = role
        self.content = content
    }
}

public struct OpenAIDecisionRequest: Encodable, Sendable, Equatable {
    public var model: String
    public var input: [OpenAIDecisionMessage]
    public var questions: [OpenAIDecisionQuestion]

    public init(model: String = GPT6LunaClient.defaultModel, input: [OpenAIDecisionMessage], questions: [OpenAIDecisionQuestion]) {
        self.model = model
        self.input = input
        self.questions = questions
    }
}

public struct OpenAIDecisionUsage: Decodable, Sendable, Equatable {
    public var inputTokens: Int
    public var outputTokens: Int

    public init(inputTokens: Int = 0, outputTokens: Int = 0) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
    }

    private enum CodingKeys: String, CodingKey {
        case inputTokens = "input_tokens"
        case outputTokens = "output_tokens"
        case promptTokens = "prompt_tokens"
        case completionTokens = "completion_tokens"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        inputTokens = try c.decodeIfPresent(Int.self, forKey: .inputTokens)
            ?? c.decodeIfPresent(Int.self, forKey: .promptTokens)
            ?? 0
        outputTokens = try c.decodeIfPresent(Int.self, forKey: .outputTokens)
            ?? c.decodeIfPresent(Int.self, forKey: .completionTokens)
            ?? 0
    }
}

public enum OpenAIDecisionAnswerPayload: Sendable, Equatable {
    case predicate(probability: Double)
    case choice(value: String, probabilities: [String: Double])
    case score(value: Double, probabilities: [String: Double])
}

public struct OpenAIDecisionAnswer: Sendable, Equatable {
    public var name: String
    public var payload: OpenAIDecisionAnswerPayload
}

public struct OpenAIDecisionResponse: Sendable, Equatable {
    public var id: String?
    public var model: String
    public var answersByName: [String: OpenAIDecisionAnswerPayload]
    public var usage: OpenAIDecisionUsage
    public var latencyMs: Double
}

// MARK: - Client

/// Direct HTTP client for OpenAI's Decisions API (`POST /v1/decisions`) on the user's own key.
public final class GPT6LunaClient: Sendable {
    public static let defaultBaseURL = URL(string: "https://api.openai.com/v1")!
    public static let defaultModel = "gpt-6-luna"
    public static let maxQuestionsPerBatch = 400

    public let baseURL: URL
    public let model: String
    private let apiKey: String
    private let transport: any HTTPTransport
    private let timeoutMs: Int
    private let maxRetryDelayMs: Int

    public init(
        apiKey: String,
        baseURL: URL = GPT6LunaClient.defaultBaseURL,
        model: String = GPT6LunaClient.defaultModel,
        timeout: TimeInterval = 2.5,
        maxRetryDelayMs: Int = 1000,
        transport: (any HTTPTransport)? = nil
    ) throws {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw DeciderError.unavailable("OpenAI API key is empty")
        }
        guard !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DeciderError.malformed("model name cannot be empty")
        }
        self.apiKey = trimmed
        self.baseURL = baseURL
        self.model = model
        self.timeoutMs = max(50, Int((timeout * 1000).rounded()))
        self.maxRetryDelayMs = max(0, maxRetryDelayMs)
        self.transport = transport ?? URLSessionHTTPTransport(timeout: timeout, userAgent: "spacewalk/0.1")
    }

    /// Sends one batched `POST /v1/decisions` request and strictly validates every returned answer.
    public func decide(
        input: [OpenAIDecisionMessage],
        questions: [OpenAIDecisionQuestion]
    ) async throws -> OpenAIDecisionResponse {
        guard !questions.isEmpty, questions.count <= Self.maxQuestionsPerBatch else {
            throw DeciderError.malformed("question count \(questions.count) outside 1...\(Self.maxQuestionsPerBatch)")
        }
        let uniqueNames = Set(questions.map(\.name))
        guard uniqueNames.count == questions.count else {
            throw DeciderError.malformed("duplicate question names in batch")
        }

        let reqBody = OpenAIDecisionRequest(model: model, input: input, questions: questions)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let payload: Data
        do {
            payload = try encoder.encode(reqBody)
        } catch {
            throw DeciderError.malformed("failed to encode Decisions request: \(error)")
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
                    fallbackModel: model,
                    latencyMs: latencyMs
                )
            case 429, 503:
                let retryMs = Self.retryAfterMs(http)
                guard attempt == 1, !Task.isCancelled, maxRetryDelayMs > 0 else {
                    throw DeciderError.unavailable(http.statusCode == 429 ? "OpenAI rate limited (HTTP 429)" : "OpenAI unavailable (HTTP 503)")
                }
                let delay = min(retryMs ?? 500, maxRetryDelayMs)
                try? await Task.sleep(for: .milliseconds(delay))
                if Task.isCancelled { throw DeciderError.cancelled }
                continue
            case 401, 403:
                throw DeciderError.unavailable("OpenAI API key rejected (HTTP \(http.statusCode))")
            case 402:
                throw DeciderError.unavailable("OpenAI billing/quota required (HTTP 402)")
            default:
                throw DeciderError.unavailable("OpenAI Decisions HTTP \(http.statusCode)")
            }
        }
    }

    /// Validates the API key via `GET <baseURL>/models`, sending only the `Authorization` header
    /// and zero screen or user data.
    public func validateKey() async -> Bool {
        var req = URLRequest(url: endpointURL(path: "models"))
        req.httpMethod = "GET"
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        do {
            let (data, http) = try await transport.send(req)
            guard (200..<300).contains(http.statusCode) else { return false }
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
            return obj["data"] != nil || obj["id"] != nil || obj["models"] != nil
        } catch {
            return false
        }
    }

    // MARK: Decoding & validation

    private struct RawResponse: Decodable {
        let id: String?
        let model: String?
        let answers: [RawAnswer]
        let usage: OpenAIDecisionUsage?
    }

    private struct RawProbEntry: Decodable {
        let value: String
        let probability: Double
    }

    private struct RawAnswer: Decodable {
        let name: String
        let type: String?
        let probability: Double?
        let choice: String?
        let score: Double?
        let probabilities: [String: Double]

        private enum CodingKeys: String, CodingKey {
            case name, type, probability, choice, score, probabilities
        }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = try c.decode(String.self, forKey: .name)
            type = try c.decodeIfPresent(String.self, forKey: .type)
            probability = try c.decodeIfPresent(Double.self, forKey: .probability)
            choice = try c.decodeIfPresent(String.self, forKey: .choice)
            score = try c.decodeIfPresent(Double.self, forKey: .score)
            if let list = try? c.decode([RawProbEntry].self, forKey: .probabilities) {
                var map: [String: Double] = [:]
                for item in list { map[item.value] = item.probability }
                probabilities = map
            } else if let dict = try? c.decode([String: Double].self, forKey: .probabilities) {
                probabilities = dict
            } else {
                probabilities = [:]
            }
        }
    }

    static func decodeAndValidate(
        data: Data,
        questions: [OpenAIDecisionQuestion],
        fallbackModel: String,
        latencyMs: Double
    ) throws -> OpenAIDecisionResponse {
        let raw: RawResponse
        do {
            raw = try JSONDecoder().decode(RawResponse.self, from: data)
        } catch {
            throw DeciderError.malformed("invalid OpenAI Decisions JSON: \(error)")
        }

        var byName: [String: RawAnswer] = [:]
        for ans in raw.answers {
            guard byName[ans.name] == nil else {
                throw DeciderError.malformed("duplicate answer for '\(ans.name)'")
            }
            byName[ans.name] = ans
        }
        func isUnit(_ v: Double) -> Bool { v.isFinite && v >= 0 && v <= 1 }

        var validated: [String: OpenAIDecisionAnswerPayload] = [:]
        for q in questions {
            guard let ans = byName[q.name] else {
                throw DeciderError.malformed("missing answer for '\(q.name)'")
            }
            if ans.type == "refusal" {
                throw DeciderError.malformed("model refused question '\(q.name)'")
            }

            switch q.type {
            case .predicate:
                guard ans.type == nil || ans.type == "predicate",
                      let p = ans.probability, isUnit(p) else {
                    throw DeciderError.malformed("invalid predicate answer for '\(q.name)'")
                }
                validated[q.name] = .predicate(probability: p)

            case .choice:
                guard ans.type == nil || ans.type == "choice",
                      let chosen = ans.choice else {
                    throw DeciderError.malformed("missing choice value for '\(q.name)'")
                }
                let allowed = Set((q.choices ?? []).map(\.value))
                guard allowed.contains(chosen) else {
                    throw DeciderError.malformed("choice '\(chosen)' for '\(q.name)' is not an offered option")
                }
                guard ans.probabilities.values.allSatisfy(isUnit) else {
                    throw DeciderError.malformed("choice probability out of range for '\(q.name)'")
                }
                guard Set(ans.probabilities.keys).isSubset(of: allowed) else {
                    throw DeciderError.malformed("unknown probability key for '\(q.name)'")
                }
                validated[q.name] = .choice(value: chosen, probabilities: ans.probabilities)

            case .score:
                let maxLevel = Double(max(1, (q.levels?.count ?? 2) - 1))
                guard ans.type == nil || ans.type == "score",
                      let s = ans.score, s.isFinite, s >= 0, s <= maxLevel + 0.05 else {
                    throw DeciderError.malformed("invalid score answer for '\(q.name)'")
                }
                guard ans.probabilities.values.allSatisfy(isUnit) else {
                    throw DeciderError.malformed("score probability out of range for '\(q.name)'")
                }
                validated[q.name] = .score(value: s, probabilities: ans.probabilities)
            }
        }

        return OpenAIDecisionResponse(
            id: raw.id,
            model: raw.model ?? fallbackModel,
            answersByName: validated,
            usage: raw.usage ?? OpenAIDecisionUsage(),
            latencyMs: latencyMs
        )
    }

    // MARK: HTTP helpers

    private func endpointURL(path: String) -> URL {
        baseURL.appending(path: path)
    }

    private func post(path: String, body: Data) async throws -> (Data, HTTPURLResponse) {
        var req = URLRequest(url: endpointURL(path: path))
        req.httpMethod = "POST"
        req.httpBody = body
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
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
