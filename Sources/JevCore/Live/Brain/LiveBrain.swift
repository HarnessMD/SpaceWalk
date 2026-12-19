import Foundation
import Synchronization

/// One live model on the person's own key that carries a request through: it hears the words, sees the named
/// controls, calls tools and is told what each one changed. `LiveSession` is the one implementation; the provider
/// is a `LiveWire`.
public protocol LiveBrain: Sendable {
    func hasKey() async -> Bool
    /// The setting is on. No key or no network is found out on use, and today's path takes the request.
    var isOn: Bool { get }
    /// Opens the socket ahead of the words. Sends the instructions and the tools, nothing of the person's or the screen's.
    func warm() async
    /// Someone is speaking near the Mac, perhaps not to it. Opens the socket too, but less often when nothing comes of it.
    func hear() async
    /// Opens the socket if need be, and says whether a request can be given to it now.
    func ready() async -> Bool
    /// Starts one request. The stream ends with the request, with `cancel`, or after `.lost`.
    func begin(_ turn: BrainTurn) async throws -> AsyncStream<BrainEvent>
    /// The results of one `.calls` event, in its order.
    func answer(_ results: [BrainResult]) async throws
    /// The request is over. `outcome` is one of ours and stays in memory, so the next request can refer to this one.
    func finish(words: String, outcome: String, last: [BrainResult]) async
    /// Stop: nothing this request asked for arrives after it.
    func cancel() async
}

public enum BrainDisplay {
    final class AnswerFlag: Sendable {
        private let value = Mutex(false)
        func mark() { value.withLock { $0 = true } }
        var shown: Bool { value.withLock { $0 } }
    }
    @TaskLocal static var answered: AnswerFlag?
    /// Cumulative answer, checklist and number of completed steps for this request.
    @TaskLocal public static var update: (@Sendable (String, [String], Int) -> Void)?
}

public enum LiveBrainSettings {
    public static var vision: Bool { UserDefaults.standard.object(forKey: HardModels.vision) as? Bool ?? true }
    public static let enabled = "live.brain"
    public static var isOn: Bool { UserDefaults.standard.object(forKey: enabled) as? Bool ?? true }
    /// Not shown in Settings: which Gemini model, for comparing them. Anything but a name in `GeminiWire.models` is ignored.
    public static let gemini = "live.brain.gemini"
}

/// What a request starts with. `text` is JSON: the words, the screen, and what was done before.
public struct BrainTurn: Sendable {
    public var text: String
    /// The phrase itself, 16-bit mono PCM at `VoiceTape.rate`.
    public var voice: Data?
    /// A JPEG of the front window, only with the Vision switch on.
    public var picture: Data?
    public init(text: String, voice: Data? = nil, picture: Data? = nil) { self.text = text; self.voice = voice; self.picture = picture }
}

public struct BrainCall: Sendable, Equatable {
    public var id: String, name: String
    public var args: [String: JSONValue]
    public init(id: String, name: String, args: [String: JSONValue]) { self.id = id; self.name = name; self.args = args }
    func string(_ key: String) -> String? {
        guard case .string(let s)? = args[key] else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
    func int(_ key: String) -> Int? {
        if case .number(let n)? = args[key], n.isFinite, abs(n) < 1_000_000 { return Int(n) }
        return string(key).flatMap(Int.init)
    }
    func bool(_ key: String) -> Bool? { if case .bool(let b)? = args[key] { b } else { nil } }
}

public struct BrainResult: Sendable {
    public var call: BrainCall
    public var body: [String: JSONValue]
    public var picture: Data?
    public init(call: BrainCall, body: [String: JSONValue], picture: Data? = nil) { self.call = call; self.body = body; self.picture = picture }
}

public enum BrainEvent: Sendable {
    /// Steps to run in order. They wait for one `answer`.
    case calls([BrainCall])
    /// The model took these back before they were answered.
    case cancelled([String])
    /// More of its short answer.
    case text(String)
    /// It has nothing more to do.
    case done
    case lost(BrainFailure)
}

public enum BrainFailure: String, Error, Sendable {
    case off, missingKey = "no_key", invalidKey = "invalid_key", billing, budget, rateLimited = "rate_limited"
    case timeout, network, refused, protocolError = "protocol"
}

/// Tokens one model turn was billed for.
public struct BrainUsage: Sendable, Equatable {
    public var textIn = 0, audioIn = 0, imageIn = 0, cachedIn = 0, textOut = 0, audioOut = 0
    var input: Int { textIn + audioIn + imageIn + cachedIn }
}

/// US dollars for a million tokens.
struct BrainPrices: Sendable {
    let textIn, audioIn, imageIn, cachedIn, textOut, audioOut: Double
    func cost(_ u: BrainUsage) -> Double {
        (Double(u.textIn) * textIn + Double(u.audioIn) * audioIn + Double(u.imageIn) * imageIn + Double(u.cachedIn) * cachedIn
            + Double(u.textOut) * textOut + Double(u.audioOut) * audioOut) / 1_000_000
    }
}

struct BrainTool: Sendable {
    struct Field: Sendable {
        let name, kind, about: String
        var choices: [String] = []
        var optional = false
    }
    let name, about: String
    var fields: [Field] = []

    /// JSON Schema, as both providers take it.
    var parameters: [String: Any] {
        var properties: [String: Any] = [:]
        for f in fields {
            var p: [String: Any] = ["type": f.kind, "description": f.about]
            if !f.choices.isEmpty { p["enum"] = f.choices }
            properties[f.name] = p
        }
        return ["type": "object", "properties": properties, "required": fields.filter { !$0.optional }.map(\.name)]
    }
}

/// What a provider's message means.
enum WireEvent: Sendable {
    case ready
    case calls([BrainCall])
    case cancelled([String])
    case text(String)
    case done
    case usage(BrainUsage)
    /// The newest point this session can be taken up from again.
    case handle(String)
    /// The provider closes this connection soon.
    case closing
    /// The client owes the provider this message.
    case send(String)
    case failed(BrainFailure)
}

/// One provider's messages. It holds what one connection needs and nothing more: `setup` starts it again.
protocol LiveWire: Sendable {
    var backend: DeciderBackendID { get }
    var model: String { get }
    var prices: BrainPrices { get }
    /// The server keeps the context for a `handle`. Without it a new connection starts empty.
    var resumes: Bool { get }
    /// The model may still say something after the last results of a request.
    var trails: Bool { get }
    func request(key: String) -> URLRequest
    mutating func setup(handle: String?) -> [String]
    mutating func begin(_ turn: BrainTurn) -> [String]
    mutating func answer(_ results: [BrainResult]) -> [String]
    /// The last results of a request that is over: the model is not asked to go on.
    mutating func close(_ results: [BrainResult]) -> [String]
    mutating func read(_ message: Data) -> [WireEvent]
}

enum WireJSON {
    static func text(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
    static func plain(_ value: JSONValue) -> Any {
        switch value {
        case .string(let s): s
        case .number(let n): n.rounded() == n && abs(n) < 1e15 ? Int(n) as Any : n as Any
        case .bool(let b): b
        case .null: NSNull()
        case .array(let a): a.map(plain)
        case .object(let o): o.mapValues(plain)
        }
    }
    static func plain(_ body: [String: JSONValue]) -> [String: Any] { body.mapValues(plain) }
    static func args(_ any: Any?) -> [String: JSONValue] {
        guard let any, JSONSerialization.isValidJSONObject(any), let data = try? JSONSerialization.data(withJSONObject: any),
              let args = try? JSONDecoder().decode([String: JSONValue].self, from: data) else { return [:] }
        return args
    }
    static func object(_ data: Data) -> [String: Any]? { try? JSONSerialization.jsonObject(with: data) as? [String: Any] }
}
