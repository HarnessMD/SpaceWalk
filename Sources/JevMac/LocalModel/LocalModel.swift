import Foundation
import JevCore

/// A small model that runs on this Mac and picks workflows for a spoken request.
///
/// It answers in JSON whose ids can only be ones the caller allowed, or `none`. Nothing leaves the Mac:
/// there is no hosted call and no key. `docs/local-model.md` has the runtime, the paths and the measured times.
public protocol LocalModel: Sendable {
    /// Starts the runtime, loads the weights and runs one request to warm it. Call at app launch.
    /// A model that is loaded already answers at once.
    func load() async throws -> LocalModelLoad

    /// Call when the talk key goes down. It wakes the GPU with one pass and keeps `prefix`, the words every
    /// prompt starts with, ready, so the request that follows only reads what is new.
    @discardableResult
    func prewarm(prefix: String?) async throws -> LocalModelTimeline

    /// One request. Cancelling the task stops it at the next token and throws `CancellationError`.
    func generate(prompt: String, allowedIds: [String], options: LocalModelOptions) async throws -> LocalModelReply

    /// Stops the request that is running, if any. For a caller that does not hold its task.
    func cancel()

    /// What the runtime holds in memory now.
    func memory() async throws -> LocalModelMemory

    /// Ends the runtime. `load()` starts it again.
    func shutdown()
}

extension LocalModel {
    public func generate(prompt: String, allowedIds: [String]) async throws -> LocalModelReply {
        try await generate(prompt: prompt, allowedIds: allowedIds, options: LocalModelOptions())
    }
}

public struct LocalModelOptions: Sendable, Equatable {
    /// Slot names for each allowed id. With them a step can only name a slot its workflow has.
    /// An id that is missing here may use any slot name.
    public var slots: [String: [String]]
    /// Whether `{"id":"none"}` is a legal answer, for a request no allowed workflow fits.
    public var allowNone: Bool
    public var maxTokens: Int
    /// The most steps one answer may hold.
    public var maxSteps: Int
    /// A slot value longer than this many tokens ends the answer: the model has gone astray.
    public var maxValueTokens: Int
    /// True when `prompt` is the whole text to read, chat markers included. False wraps it as the user's turn.
    public var raw: Bool

    public init(slots: [String: [String]] = [:], allowNone: Bool = true, maxTokens: Int = 96, maxSteps: Int = 4,
                maxValueTokens: Int = 32, raw: Bool = false) {
        self.slots = slots; self.allowNone = allowNone; self.maxTokens = maxTokens; self.maxSteps = maxSteps
        self.maxValueTokens = maxValueTokens; self.raw = raw
    }
}

/// One step of the answer: a workflow id from the allowed list, or `none`, and the words for its slots.
public struct LocalModelStep: Sendable, Equatable, Codable {
    public var id: String
    public var slots: [String: String]
    public init(id: String, slots: [String: String] = [:]) { self.id = id; self.slots = slots }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        slots = try c.decodeIfPresent([String: String].self, forKey: .slots) ?? [:]
    }
}

public struct LocalModelReply: Sendable, Equatable {
    public var steps: [LocalModelStep]
    /// The steps as JSON: `{"steps":[{"id":"file.open","slots":{"file":"budget"}}]}`.
    public var json: String
    /// What the model wrote, before it was parsed.
    public var text: String
    /// The model's own probability for the ids and slot names it chose, from 0 to 1. Slot values are not in it.
    public var confidence: Double
    /// True when a line was cut short and only part of it could be kept.
    public var repaired: Bool
    /// Why the answer ended: `eos`, `max_tokens` or `value_too_long`.
    public var end: String
    public var timeline: LocalModelTimeline
}

/// Where one call's time went, in milliseconds.
public struct LocalModelTimeline: Sendable, Equatable {
    /// On the caller's clock, from writing the request: the first token arriving, and the whole answer.
    public var firstTokenMs: Double?
    public var totalMs: Double
    /// On the runtime's clock, from reading the request: `queued`, `tokenized`, `first_token`,
    /// `first_id` (the first step's workflow is known), `first_step` (the first step is complete) and `total`.
    public var model: [String: Double]
    public var promptTokens: Int
    /// How many of the prompt's tokens were ready from the call before.
    public var cachedTokens: Int
    public var outTokens: Int

    public init(firstTokenMs: Double? = nil, totalMs: Double, model: [String: Double] = [:], promptTokens: Int = 0,
                cachedTokens: Int = 0, outTokens: Int = 0) {
        self.firstTokenMs = firstTokenMs; self.totalMs = totalMs; self.model = model
        self.promptTokens = promptTokens; self.cachedTokens = cachedTokens; self.outTokens = outTokens
    }

    /// The fields of a `local_model` log event. Times and counts only, never the request's words.
    public var fields: [String: JSONValue] {
        var out: [String: JSONValue] = [
            "first_token_ms": firstTokenMs.map { .number($0.rounded()) } ?? .null, "total_ms": .number(totalMs.rounded()),
            "prompt_tokens": .number(Double(promptTokens)), "cached_tokens": .number(Double(cachedTokens)),
            "out_tokens": .number(Double(outTokens)),
        ]
        for (name, ms) in model { out["model_\(name)_ms"] = .number((ms * 10).rounded() / 10) }
        return out
    }
}

public struct LocalModelLoad: Sendable, Equatable {
    /// From starting the runtime to its first answer being possible, on the caller's clock. 0 when it was loaded already.
    public var coldMs: Double
    /// The runtime's own split of that time: `import_ms`, `weights_ms`, `tokenizer_ms`, `warm_ms`, and their sum `start_ms`.
    public var stages: [String: Double]
    public var pid: Int32
}

public struct LocalModelMemory: Sendable, Equatable {
    /// What Activity Monitor shows as Memory for the runtime's process, in megabytes. Nil when it could not be read.
    public var footprintMB: Double?
    public var residentPeakMB: Double
    /// Weights and caches the model holds on the GPU, the most it has held, and freed buffers kept for reuse.
    public var gpuActiveMB: Double
    public var gpuPeakMB: Double
    public var gpuCacheMB: Double
}

public enum LocalModelError: Error, CustomStringConvertible, Equatable {
    /// A file the runtime needs is not on this Mac. `what` names it for the person; `path` is where it was looked for.
    case missing(what: String, path: String)
    case socketPathTooLong(String)
    case runtimeFailed(String)
    /// The runtime's process ended while a call was waiting.
    case runtimeGone

    public var description: String {
        switch self {
        case .missing(let what, let path): "The local model's \(what) could not be found at \(path)."
        case .socketPathTooLong(let path): "The local model's socket path is too long: \(path)."
        case .runtimeFailed(let why): "The local model could not answer: \(why)"
        case .runtimeGone: "The local model's process ended."
        }
    }
}

/// One line for a log, named `local_model_load`, `local_model_prewarm` or `local_model_generate`, with times in ms.
public typealias LocalModelLog = @Sendable (_ event: String, _ fields: [String: JSONValue]) -> Void

/// Where the local model's files are. Weights are never in the repository or the app bundle.
public struct LocalModelConfig: Sendable, Equatable {
    /// The MLX model folder: `config.json`, `model.safetensors`, `tokenizer.json`.
    public var modelDirectory: URL
    /// The LoRA adapter folder (`adapter_config.json`, `adapters.safetensors`), when one is installed.
    public var adapterDirectory: URL?
    /// A Python 3.10+ that has `mlx-lm`.
    public var python: URL
    public var helperScript: URL
    /// Where the socket is made. The path must stay under 104 bytes.
    public var socketDirectory: URL
    /// The most memory the runtime keeps for reuse between requests, in megabytes.
    public var cacheMB: Int

    public static let modelName = "functiongemma-270m-it-4bit"
    public static let adapterName = "functiongemma-270m-planner-lora"
    /// The cloud-trained planner (FunctionGemma 270M fine-tuned on the catalog, 4-bit). Used before the base model
    /// when installed; it needs no adapter.
    public static let trainedName = "planner-fg270m-4bit"

    public init(modelDirectory: URL, adapterDirectory: URL? = nil, python: URL, helperScript: URL,
                socketDirectory: URL = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true), cacheMB: Int = 64) {
        self.modelDirectory = modelDirectory; self.adapterDirectory = adapterDirectory; self.python = python
        self.helperScript = helperScript; self.socketDirectory = socketDirectory; self.cacheMB = cacheMB
    }

    /// `~/Library/Application Support/SpaceWalk/Models`, beside the other local models.
    public static func modelsRoot() -> URL { Decision2ModelStore.defaultCacheDirectory() }
    /// `~/Library/Application Support/SpaceWalk/Runtime/planner`: the Python environment the helper runs in.
    public static func runtimeRoot() -> URL {
        modelsRoot().deletingLastPathComponent().appendingPathComponent("Runtime/planner", isDirectory: true)
    }

    /// The paths for this Mac. Each can be set in the environment: `SPACEWALK_PLANNER_MODEL`,
    /// `SPACEWALK_PLANNER_ADAPTER`, `SPACEWALK_PLANNER_PYTHON` (or the file `trained/planner-python`), `SPACEWALK_PLANNER_HELPER`.
    public static func resolve(environment: [String: String] = ProcessInfo.processInfo.environment,
                               workingDirectory: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)) -> LocalModelConfig {
        func path(_ name: String) -> URL? {
            guard let value = environment[name], !value.isEmpty else { return nil }
            return URL(fileURLWithPath: (value as NSString).expandingTildeInPath, relativeTo: workingDirectory).standardizedFileURL
        }
        let models = modelsRoot()
        // The trained planner: in the trained models' folder (`PickerConfig`), named by its contract.
        let run = PickerConfig.resolve(environment: environment)
        let trained = run.directory.appendingPathComponent(run.contractValues.planner, isDirectory: true)
        let useTrained = path("SPACEWALK_PLANNER_MODEL") == nil
            && FileManager.default.fileExists(atPath: trained.appendingPathComponent("model.safetensors").path)
        let adapter = path("SPACEWALK_PLANNER_ADAPTER") ?? (useTrained ? nil : {
            let installed = models.appendingPathComponent(adapterName, isDirectory: true)
            return FileManager.default.fileExists(atPath: installed.appendingPathComponent("adapters.safetensors").path) ? installed : nil
        }())
        let bundled = Bundle.main.resourceURL?.appendingPathComponent("LocalModel/planner_helper.py")
        let helper = path("SPACEWALK_PLANNER_HELPER")
            ?? bundled.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
            ?? workingDirectory.appendingPathComponent("Resources/LocalModel/planner_helper.py")
        return LocalModelConfig(
            modelDirectory: path("SPACEWALK_PLANNER_MODEL") ?? (useTrained ? trained : models.appendingPathComponent(modelName, isDirectory: true)),
            adapterDirectory: adapter,
            python: path("SPACEWALK_PLANNER_PYTHON") ?? pythonFile(in: run.directory) ?? runtimeRoot().appendingPathComponent("bin/python3"),
            helperScript: helper)
    }

    /// An app opened from Finder gets no environment, so the Python path can also be one line in
    /// `trained/planner-python`. Nil when that file is absent or empty.
    static func pythonFile(in run: URL) -> URL? {
        guard let text = try? String(contentsOf: run.appendingPathComponent("planner-python"), encoding: .utf8),
              let line = text.split(whereSeparator: \.isNewline).first?.trimmingCharacters(in: .whitespaces), !line.isEmpty else { return nil }
        return URL(fileURLWithPath: (line as NSString).expandingTildeInPath).standardizedFileURL
    }

    /// The first file that is missing, or nil when the runtime can start.
    public func firstMissing() -> LocalModelError? {
        let files = FileManager.default
        let needed: [(String, URL)] = [
            ("weights", modelDirectory.appendingPathComponent("model.safetensors")),
            ("tokenizer", modelDirectory.appendingPathComponent("tokenizer.json")),
            ("Python runtime", python), ("helper script", helperScript),
        ] + (adapterDirectory.map { [("adapter", $0.appendingPathComponent("adapters.safetensors"))] } ?? [])
        for (what, url) in needed where !files.fileExists(atPath: url.path) { return .missing(what: what, path: url.path) }
        return nil
    }
}
