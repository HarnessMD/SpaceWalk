import Foundation

/// OpenAI Realtime over a WebSocket, checked against its docs on 2026-12-19. It can answer in text, so no audio is
/// asked for. `response.create` is sent once, when every call of the last response has its result: the rule, and the
/// wait for `response.done`, follow Open Skydive's realtime client (MIT or Apache-2.0, see NOTICES.md).
struct OpenAIWire: LiveWire {
    let backend = DeciderBackendID.gpt6Luna
    let prices = BrainPrices(textIn: 4, audioIn: 32, imageIn: 5, cachedIn: 0.4, textOut: 24, audioOut: 64)
    let resumes = false, trails = false
    let model: String
    let system: String
    let tools: [BrainTool]
    var url = URL(string: "wss://api.openai.com/v1/realtime")!
    /// A response is being made. Asking for another one meanwhile is an error.
    private var active = false
    private var wanted = false
    /// The one picture the conversation holds. Older ones are taken out: each costs time and money again on every turn,
    /// and on 2026-12-19 the first step went from 1.2 to 3.7 seconds over 26 requests with them left in.
    private var shown: String?
    private var pictures = 0
    private static let dropping = "drop_"

    init(model: String, system: String, tools: [BrainTool]) { self.model = model; self.system = system; self.tools = tools }

    func request(key: String) -> URLRequest {
        var r = URLRequest(url: url.appending(queryItems: [URLQueryItem(name: "model", value: model)]), timeoutInterval: 10)
        r.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        return r
    }

    mutating func setup(handle: String?) -> [String] {
        active = false; wanted = false; shown = nil
        let declared: [[String: Any]] = tools.map { ["type": "function", "name": $0.name, "description": $0.about, "parameters": $0.parameters] }
        return [WireJSON.text(["type": "session.update", "session": [
            "type": "realtime", "model": model, "instructions": system, "output_modalities": ["text"],
            "reasoning": ["effort": "minimal"], "tools": declared, "tool_choice": "auto", "parallel_tool_calls": true,
            "audio": ["input": ["format": ["type": "audio/pcm", "rate": VoiceTape.rate], "turn_detection": NSNull()] as [String: Any]],
            "truncation": ["type": "retention_ratio", "retention_ratio": 0.5, "token_limits": ["post_instructions": 16_000]] as [String: Any],
        ] as [String: Any]])]
    }

    mutating func begin(_ turn: BrainTurn) -> [String] {
        var content: [[String: Any]] = [["type": "input_text", "text": turn.text]]
        if let voice = turn.voice, !voice.isEmpty { content.append(["type": "input_audio", "audio": voice.base64EncodedString()]) }
        return (turn.picture.map { show($0) } ?? drop()) + [Self.message(content)] + create()
    }

    mutating func answer(_ results: [BrainResult]) -> [String] {
        guard !results.isEmpty else { return [] }
        return outputs(results) + (results.compactMap(\.picture).last.map { show($0) } ?? []) + create()
    }
    /// The request is over, and its picture goes too, so later requests do not carry it. The next one brings its own.
    mutating func close(_ results: [BrainResult]) -> [String] { outputs(results) + drop() }

    private func outputs(_ results: [BrainResult]) -> [String] {
        results.map {
            WireJSON.text(["type": "conversation.item.create", "item": [
                "type": "function_call_output", "call_id": $0.call.id, "output": WireJSON.text(WireJSON.plain($0.body)),
            ]])
        }
    }

    private mutating func drop() -> [String] {
        guard let old = shown else { return [] }
        shown = nil
        return [WireJSON.text(["type": "conversation.item.delete", "item_id": old, "event_id": Self.dropping + old])]
    }
    private mutating func show(_ jpeg: Data) -> [String] {
        let old = drop()
        pictures += 1
        let id = "picture_\(pictures)"
        shown = id
        return old + [WireJSON.text(["type": "conversation.item.create", "item": ["id": id, "type": "message", "role": "user", "content": [
                ["type": "input_image", "image_url": "data:image/jpeg;base64," + jpeg.base64EncodedString()]]] as [String: Any]])]
    }
    private static func message(_ content: [[String: Any]]) -> String {
        WireJSON.text(["type": "conversation.item.create", "item": ["type": "message", "role": "user", "content": content] as [String: Any]])
    }
    private mutating func create() -> [String] {
        guard !active else { wanted = true; return [] }
        active = true; wanted = false
        return [WireJSON.text(["type": "response.create"])]
    }

    mutating func read(_ message: Data) -> [WireEvent] {
        guard let json = WireJSON.object(message) else { return [] }
        switch json["type"] as? String {
        case "session.updated": return [.ready]
        case "response.output_text.delta": return (json["delta"] as? String).map { [.text($0)] } ?? []
        case "response.done":
            active = false
            let response = json["response"] as? [String: Any] ?? [:]
            var out: [WireEvent] = (response["usage"] as? [String: Any]).map { [.usage(Self.usage($0))] } ?? []
            let status = response["status"] as? String
            guard status == "completed" else {
                let code = ((response["status_details"] as? [String: Any])?["error"] as? [String: Any])?["code"] as? String
                return out + [.failed(Self.failure(code))]
            }
            let calls = (response["output"] as? [[String: Any]] ?? []).compactMap { item -> BrainCall? in
                guard item["type"] as? String == "function_call", let id = item["call_id"] as? String, let name = item["name"] as? String else { return nil }
                let args = (item["arguments"] as? String).flatMap { WireJSON.object(Data($0.utf8)) }
                return BrainCall(id: id, name: name, args: WireJSON.args(args))
            }
            if !calls.isEmpty { out.append(.calls(calls)) }
            else if wanted { out += create().map(WireEvent.send) }
            else { out.append(.done) }
            return out
        case "error":
            // The provider had already trimmed that picture away itself.
            if ((json["error"] as? [String: Any])?["event_id"] as? String)?.hasPrefix(Self.dropping) == true { return [] }
            return [.failed(Self.failure((json["error"] as? [String: Any])?["code"] as? String))]
        default: return []
        }
    }

    private static func failure(_ code: String?) -> BrainFailure {
        switch code {
        case "invalid_api_key"?: .invalidKey
        case "insufficient_quota"?, "billing_hard_limit_reached"?: .billing
        case "rate_limit_exceeded"?: .rateLimited
        default: .refused
        }
    }

    private static func usage(_ u: [String: Any]) -> BrainUsage {
        let into = u["input_token_details"] as? [String: Any] ?? [:], out = u["output_token_details"] as? [String: Any] ?? [:]
        let cached = into["cached_tokens_details"] as? [String: Any] ?? [:]
        func n(_ d: [String: Any], _ key: String) -> Int { d[key] as? Int ?? 0 }
        var r = BrainUsage()
        r.cachedIn = n(into, "cached_tokens")
        r.audioIn = max(0, n(into, "audio_tokens") - n(cached, "audio_tokens"))
        r.imageIn = max(0, n(into, "image_tokens") - n(cached, "image_tokens"))
        r.textIn = max(0, n(u, "input_tokens") - r.cachedIn - r.audioIn - r.imageIn)
        r.audioOut = n(out, "audio_tokens")
        r.textOut = max(0, n(u, "output_tokens") - r.audioOut)
        return r
    }
}
