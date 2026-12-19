import Foundation

/// Gemini Live over `BidiGenerateContent`. The message shapes and the order of a tool answer follow Spacedive's
/// LiveClient (MIT, see NOTICES.md), checked against Google's docs on 2026-12-19:
/// - It answers in audio only, so the short answer is the transcript of that audio. The audio is dropped.
/// - Tools are NON_BLOCKING unless told otherwise. Ours block: a step must not be guessed at before its result.
/// - `clientContent` keeps its order and `realtimeInput` does not, so the words and the screen go first, as content
///   with the turn left open, and the voice then closes the turn.
/// - `model` turns in `clientContent` are refused by `gemini-live-1`, so nothing here sends one.
struct GeminiWire: LiveWire {
    static let host = "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
    let backend = DeciderBackendID.geminiDecision2
    /// List prices are the same for both. Only `gemini-live-1` has a lower one for cached input ($0.0375 for text).
    static let models = ["gemini-4-live", "gemini-live-1"]
    var prices: BrainPrices { BrainPrices(textIn: 0.75, audioIn: 3, imageIn: 1, cachedIn: model == "gemini-live-1" ? 0.0375 : 0.75, textOut: 4.5, audioOut: 12) }
    let resumes = true, trails = true
    let model: String
    let system: String
    let tools: [BrainTool]
    var url = URL(string: GeminiWire.host)!

    init(model: String, system: String, tools: [BrainTool]) { self.model = model; self.system = system; self.tools = tools }

    /// In a header: an address ends up in logs.
    func request(key: String) -> URLRequest {
        var r = URLRequest(url: url, timeoutInterval: 10)
        r.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        return r
    }

    mutating func setup(handle: String?) -> [String] {
        let declared: [[String: Any]] = tools.map {
            ["name": $0.name, "description": $0.about, "parameters": $0.parameters,
             "behavior": [BrainTools.finish, "answer"].contains($0.name) ? "NON_BLOCKING" : "BLOCKING"]
        }
        return [WireJSON.text(["setup": [
            "model": "models/" + model,
            "generationConfig": ["responseModalities": ["AUDIO"]],
            "systemInstruction": ["parts": [["text": system]]],
            "tools": [["functionDeclarations": declared]],
            // The Mac decides when the phrase ends, not the server.
            "realtimeInputConfig": ["automaticActivityDetection": ["disabled": true]],
            "outputAudioTranscription": [String: Any](),
            "sessionResumption": handle.map { ["handle": $0] } ?? [String: Any](),
            "contextWindowCompression": ["triggerTokens": "16000", "slidingWindow": ["targetTokens": "8000"]],
        ] as [String: Any]])]
    }

    mutating func begin(_ turn: BrainTurn) -> [String] {
        var parts: [[String: Any]] = [["text": turn.text]]
        if let jpeg = turn.picture { parts.append(["inlineData": ["mimeType": "image/jpeg", "data": jpeg.base64EncodedString()]]) }
        let voice = turn.voice.flatMap { $0.isEmpty ? nil : $0 }
        var out = [WireJSON.text(["clientContent": ["turns": [["role": "user", "parts": parts]], "turnComplete": voice == nil] as [String: Any]])]
        guard let voice else { return out }
        out.append(WireJSON.text(["realtimeInput": ["activityStart": [String: Any]()]]))
        for start in stride(from: 0, to: voice.count, by: 48_000) {
            let chunk = voice.subdata(in: voice.startIndex + start ..< voice.startIndex + min(start + 48_000, voice.count))
            out.append(WireJSON.text(["realtimeInput": ["audio": ["mimeType": "audio/pcm;rate=\(VoiceTape.rate)", "data": chunk.base64EncodedString()]]]))
        }
        out.append(WireJSON.text(["realtimeInput": ["activityEnd": [String: Any]()]]))
        return out
    }

    mutating func answer(_ results: [BrainResult]) -> [String] { respond(results, silent: false) }
    mutating func close(_ results: [BrainResult]) -> [String] { respond(results, silent: true) }

    private func respond(_ results: [BrainResult], silent: Bool) -> [String] {
        guard !results.isEmpty else { return [] }
        let responses: [[String: Any]] = results.map { r in
            var one: [String: Any] = ["id": r.call.id, "name": r.call.name, "response": WireJSON.plain(r.body)]
            // A frame on the video stream is not seen while a call is open, so a picture goes inside its answer.
            if let jpeg = r.picture { one["parts"] = [["inlineData": ["mimeType": "image/jpeg", "data": jpeg.base64EncodedString()]]] }
            if silent, [BrainTools.finish, "answer"].contains(r.call.name) { one["scheduling"] = "SILENT" }
            return one
        }
        return [WireJSON.text(["toolResponse": ["functionResponses": responses]])]
    }

    mutating func read(_ message: Data) -> [WireEvent] {
        guard let json = WireJSON.object(message) else { return [] }
        var out: [WireEvent] = []
        if json["setupComplete"] != nil { out.append(.ready) }
        if let usage = json["usageMetadata"] as? [String: Any] { out.append(.usage(Self.usage(usage))) }
        if let update = json["sessionResumptionUpdate"] as? [String: Any], update["resumable"] as? Bool == true,
           let handle = update["newHandle"] as? String, !handle.isEmpty { out.append(.handle(handle)) }
        if json["goAway"] != nil { out.append(.closing) }
        if let gone = (json["toolCallCancellation"] as? [String: Any])?["ids"] as? [String], !gone.isEmpty { out.append(.cancelled(gone)) }
        let content = json["serverContent"] as? [String: Any]
        if let said = (content?["outputTranscription"] as? [String: Any])?["text"] as? String, !said.isEmpty { out.append(.text(said)) }
        if let calls = (json["toolCall"] as? [String: Any])?["functionCalls"] as? [[String: Any]] {
            let asked = calls.compactMap { c -> BrainCall? in
                guard let id = c["id"] as? String, let name = c["name"] as? String else { return nil }
                return BrainCall(id: id, name: name, args: WireJSON.args(c["args"]))
            }
            out.append(asked.isEmpty ? .failed(.protocolError) : .calls(asked))
        }
        if content?["turnComplete"] as? Bool == true { out.append(.done) }
        return out
    }

    private static func usage(_ u: [String: Any]) -> BrainUsage {
        func split(_ key: String) -> [String: Int] {
            var by: [String: Int] = [:]
            for d in u[key] as? [[String: Any]] ?? [] { by[(d["modality"] as? String ?? "").uppercased(), default: 0] += d["tokenCount"] as? Int ?? 0 }
            return by
        }
        let into = split("promptTokensDetails"), out = split("responseTokensDetails")
        var r = BrainUsage()
        r.audioIn = into["AUDIO"] ?? 0; r.imageIn = (into["IMAGE"] ?? 0) + (into["VIDEO"] ?? 0)
        let text = max(0, (u["promptTokenCount"] as? Int ?? 0) - r.audioIn - r.imageIn)
        // Cached sound and pictures stay at the full price: rather too much than too little.
        r.cachedIn = min(text, split("cacheTokensDetails")["TEXT"] ?? 0)
        r.textIn = text - r.cachedIn
        r.textOut = (out["TEXT"] ?? 0) + (u["thoughtsTokenCount"] as? Int ?? 0)
        // What no detail explains is counted at the dearer price.
        r.audioOut = max(0, (u["responseTokenCount"] as? Int ?? 0) - (out["TEXT"] ?? 0))
        return r
    }
}
