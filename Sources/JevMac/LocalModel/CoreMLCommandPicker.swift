import CoreML
import Foundation
import JevCore
import Synchronization

/// Where the trained models are: one training run's folder, as ml-train exports it (`artifacts/current`).
///
/// ```
/// trained/contract.json            shortlist size and thresholds of this run
/// trained/schema.json              slot types, enum spoken forms, one-line descriptions (the planner's prompt)
/// trained/picker/Picker.mlpackage  plus labels.json and tokenizer/tokenizer.json
/// trained/planner-fg270m-4bit/     the planner, MLX 4-bit (see `LocalModelConfig`)
/// ```
/// Weights are never in the repository or the app bundle.
public struct PickerConfig: Sendable, Equatable {
    /// The run's folder.
    public var directory: URL

    public static let folderName = "trained"

    public init(directory: URL) { self.directory = directory }

    /// `~/Library/Application Support/SpaceWalk/Models/trained`, or `SPACEWALK_TRAINED_MODELS`.
    public static func resolve(environment: [String: String] = ProcessInfo.processInfo.environment) -> PickerConfig {
        if let value = environment["SPACEWALK_TRAINED_MODELS"], !value.isEmpty {
            return PickerConfig(directory: URL(fileURLWithPath: (value as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL)
        }
        return PickerConfig(directory: LocalModelConfig.modelsRoot().appendingPathComponent(folderName, isDirectory: true))
    }

    /// The picker's own folder: `picker/` in a run's folder, or the folder itself when the files are there.
    var pickerDirectory: URL {
        let nested = directory.appendingPathComponent("picker", isDirectory: true)
        return FileManager.default.fileExists(atPath: nested.appendingPathComponent("labels.json").path) ? nested : directory
    }
    public var pickerFolder: URL { pickerDirectory }
    var package: URL { pickerDirectory.appendingPathComponent("Picker.mlpackage", isDirectory: true) }
    var labels: URL { pickerDirectory.appendingPathComponent("labels.json") }
    var tokenizer: URL { pickerDirectory.appendingPathComponent("tokenizer/tokenizer.json") }
    var schema: URL {
        let top = directory.appendingPathComponent("schema.json")
        return FileManager.default.fileExists(atPath: top.path) ? top : pickerDirectory.appendingPathComponent("schema.json")
    }
    var contract: URL { directory.appendingPathComponent("contract.json") }

    /// Whether the model is installed: without it the app behaves as it did before the picker.
    public var isInstalled: Bool {
        let files = FileManager.default
        return files.fileExists(atPath: package.path) && files.fileExists(atPath: labels.path) && files.fileExists(atPath: tokenizer.path)
    }

    /// The run's contract: the planner's shortlist size and folder name. Defaults when there is no contract.
    public var contractValues: (shortlist: Int, planner: String) {
        guard let data = try? Data(contentsOf: contract), let c = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let planner = c["planner"] as? [String: Any] else { return (PickerPolicy.shortlistSize, LocalModelConfig.trainedName) }
        return ((planner["shortlist_size"] as? NSNumber)?.intValue ?? PickerPolicy.shortlistSize,
                (planner["model"] as? String) ?? LocalModelConfig.trainedName)
    }
}

/// The trained command picker, run with Core ML on this Mac's CPU: as fast as the Neural Engine here, without its long first load.
///
/// Model: inputs `input_ids` and `attention_mask`, Int32 [1, L]; outputs `intent_probs` [1, ids + 1] (`none` last),
/// `multi_prob` [1], `mention_probs` [1, ids] and `tag_ids` Int32 [1, L]. See docs/LOCAL-MODEL.md.
public final class CoreMLCommandPicker: CommandPicker, @unchecked Sendable {
    public let name = "picker"
    public let schema: PickerSchema
    private let model: MLModel
    private let clicks = Mutex<ClickPicker?>(nil)
    public let tokenizer: PickerTokenizer
    private let lock = NSLock()
    /// The milliseconds of loading, for the log.
    public let loadMs: Double

    /// Nil when the model is not installed. Throws when it is there and cannot be read.
    public static func installed(_ config: PickerConfig = .resolve()) throws -> CoreMLCommandPicker? {
        guard config.isInstalled else { return nil }
        return try CoreMLCommandPicker(config: config)
    }

    public convenience init(config: PickerConfig, computeUnits: MLComputeUnits = .cpuOnly) throws {
        let start = Mono.now()
        let options = MLModelConfiguration()
        options.computeUnits = computeUnits
        let model = try MLModel(contentsOf: Self.compiledModel(config.package), configuration: options)
        try self.init(config: config, model: model, tokenizer: PickerTokenizer(contentsOf: config.tokenizer),
                      start: start, clickOptions: options)
    }

    /// Load the vocabulary alongside Core ML preparation. Only the CLI waits for click encoders.
    static func forLaunch(_ config: PickerConfig) async throws -> CoreMLCommandPicker {
        let start = Mono.now()
        async let tokenizer = PickerTokenizer(contentsOf: config.tokenizer)
        let options = MLModelConfiguration()
        options.computeUnits = .cpuOnly
        let model = try MLModel(contentsOf: compiledModel(config.package), configuration: options)
        return try await CoreMLCommandPicker(config: config, model: model, tokenizer: tokenizer,
                                             start: start, clickOptions: nil)
    }

    private init(config: PickerConfig, model: MLModel, tokenizer: PickerTokenizer, start: Double,
                 clickOptions: MLModelConfiguration?) throws {
        let schemaData = FileManager.default.fileExists(atPath: config.schema.path) ? try Data(contentsOf: config.schema) : nil
        var schema = try PickerSchema(labels: try Data(contentsOf: config.labels), schema: schemaData)
        schema.shortlistSize = config.contractValues.shortlist
        if let data = try? Data(contentsOf: config.contract),
           let config = try JSONSerialization.jsonObject(with: data) as? [String: Any],
           let picker = config["picker"] as? [String: Any] {
            schema.takesScreen = picker["takes_screen_context"] as? Bool == true
            schema.requestLength = picker["req_len"] as? Int
            schema.hardThreshold = (picker["hard_threshold"] as? NSNumber)?.floatValue ?? 0.5
            if let routes = picker["routes"] as? [String], routes != ["easy", "plan", "hard", "none"] {
                throw LocalModelError.runtimeFailed("unsupported picker route order")
            }
        }
        self.schema = schema
        self.tokenizer = tokenizer
        self.model = model
        let initial = schema.takesScreen ? clickOptions.flatMap {
            try? ClickPicker(folder: config.directory.appendingPathComponent("click"), options: $0)
        } : nil
        loadMs = (Mono.now() - start) * 1000
        clicks.withLock { $0 = initial }
    }

    // Publish both encoders together. Never hold the lock during load or inference.
    func loadClicks(_ config: PickerConfig) {
        guard schema.takesScreen else { return }
        let options = MLModelConfiguration()
        options.computeUnits = .cpuOnly
        let ready = try? ClickPicker(folder: config.directory.appendingPathComponent("click"), options: options)
        clicks.withLock { $0 = ready }
    }

    /// The compiled model, kept in the user's caches after the first compile so later launches skip it. Its name carries the
    /// size and time of every file in the package, so new weights at the same path are compiled again and the old copy goes.
    private static func cacheName(_ package: URL) throws -> String {
        let files = FileManager.default
        // FNV-1a: stable across launches, unlike `hashValue`.
        func hash(_ text: String) -> UInt64 { text.utf8.reduce(14_695_981_039_346_656_037) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 } }
        let parts = try files.subpathsOfDirectory(atPath: package.path).sorted().compactMap { name -> String? in
            let facts = try files.attributesOfItem(atPath: package.appendingPathComponent(name).path)
            guard facts[.type] as? FileAttributeType == .typeRegular else { return nil }
            let size = (facts[.size] as? NSNumber)?.int64Value ?? 0
            return "\(name):\(size):\((facts[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
        }
        let name = package.deletingPathExtension().lastPathComponent + "-"
        let place = "-" + String(hash(package.path) % 1_000_000_007, radix: 36) + ".mlmodelc"
        return name + String(hash(parts.joined(separator: "|")), radix: 36) + place
    }

    /// Also prune on cache hits. An older install can have a different path suffix.
    static func pruneCache(_ config: PickerConfig) throws {
        let files = FileManager.default
        guard let root = files.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
        let folder = root.appendingPathComponent("SpaceWalk", isDirectory: true)
        guard try folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else { return }
        let click = config.directory.appendingPathComponent("click", isDirectory: true)
        let packages = [config.package, click.appendingPathComponent("ClickQuery.mlpackage"),
                        click.appendingPathComponent("ClickElements.mlpackage")]
        let keep = try Set(packages.filter { files.fileExists(atPath: $0.path) }.map(cacheName))
        for name in try files.contentsOfDirectory(atPath: folder.path) where !keep.contains(name) {
            guard name.wholeMatch(of: /(?:Picker|ClickQuery|ClickElements)-[a-z0-9]{1,13}-[a-z0-9]{1,6}\.mlmodelc/) != nil else { continue }
            let item = folder.appendingPathComponent(name)
            guard let facts = try? files.attributesOfItem(atPath: item.path),
                  facts[.type] as? FileAttributeType == .typeDirectory else { continue }
            try? files.removeItem(at: item)
        }
    }

    static func compiledModel(_ package: URL) throws -> URL {
        let files = FileManager.default
        let folder = (files.urls(for: .cachesDirectory, in: .userDomainMask).first ?? files.temporaryDirectory)
            .appendingPathComponent("SpaceWalk", isDirectory: true)
        let cached = folder.appendingPathComponent(try cacheName(package), isDirectory: true)
        if files.fileExists(atPath: cached.path) { return cached }
        let temporary = try MLModel.compileModel(at: package)
        do {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            try files.moveItem(at: temporary, to: cached)
        } catch {
            return temporary   // compiled again next launch
        }
        return cached
    }

    public func prewarm() { _ = try? pick("open notes") }

    public func pick(_ text: String) throws -> PickerResult {
        try pick(text, screen: schema.takesScreen ? ModelScreen.line(RequestTimeline.current?.context?.snapshot()) : nil)
    }

    public func prepareClicks(_ elements: [Element]) { clicks.withLock { $0 }?.prepare(elements) }
    public func click(_ request: String, elements: [Element]) -> String? { try? clicks.withLock { $0 }?.best(request, elements) }

    public func pick(_ text: String, screen: String?) throws -> PickerResult {
        let start = Mono.now()
        let length = schema.maxLength
        let enc = tokenizer.encode(text, length: length, requestLength: schema.requestLength, screen: screen)
        let ids = try MLMultiArray(shape: [1, NSNumber(value: length)], dataType: .int32)
        let mask = try MLMultiArray(shape: [1, NSNumber(value: length)], dataType: .int32)
        for i in 0..<length { ids[i] = NSNumber(value: enc.ids[i]); mask[i] = NSNumber(value: enc.mask[i]) }
        let input = try MLDictionaryFeatureProvider(dictionary: ["input_ids": MLFeatureValue(multiArray: ids),
                                                                 "attention_mask": MLFeatureValue(multiArray: mask)])
        let out = try lock.withLock { try model.prediction(from: input) }
        guard let intent = out.featureValue(for: "intent_probs")?.multiArrayValue,
              let multi = out.featureValue(for: "multi_prob")?.multiArrayValue,
              let mention = out.featureValue(for: "mention_probs")?.multiArrayValue,
              let tags = out.featureValue(for: "tag_ids")?.multiArrayValue else {
            throw LocalModelError.runtimeFailed("the picker model gave no intent_probs, multi_prob, mention_probs or tag_ids")
        }
        let probs = Self.floats(intent), mentions = Self.floats(mention)
        let n = schema.ids.count
        guard probs.count >= n + 1 else { throw LocalModelError.runtimeFailed("the picker has \(probs.count) classes, labels say \(n + 1)") }
        var best = 0
        for i in 0..<n where probs[i] > probs[best] { best = i }
        let order = mentions.indices.sorted { mentions[$0] > mentions[$1] }.prefix(schema.shortlistSize)
        let tagIds = Self.floats(tags).map { Int($0.rounded()) }
        var result = PickerResult(bestId: schema.ids[best], confidence: Double(probs[best]), noneProbability: Double(probs[n]),
                            multi: Double(Self.floats(multi).first ?? 0), shortlist: order.compactMap { $0 < n ? schema.ids[$0] : nil },
                            slots: schema.spans(text: enc.text, offsets: enc.offsets, tagIds: tagIds), ms: (Mono.now() - start) * 1000)
        for i in schema.ids.indices where ["yt.play", "spotify.play", "music.play"].contains(schema.ids[i]) {
            result.playProbability += Double(probs[i])
        }
        if let route = (out.featureValue(for: "route_probs") ?? out.featureValue(for: "route"))?.multiArrayValue {
            result.readRoute(Self.floats(route), hard: schema.hardThreshold, threshold: schema.threshold)
        }
        return result
    }

    /// A model output as floats, whatever its element type.
    static func floats(_ a: MLMultiArray) -> [Float] {
        let count = a.count
        switch a.dataType {
        case .float32: return a.withUnsafeBufferPointer(ofType: Float.self) { Array($0.prefix(count)) }
        case .float16: return a.withUnsafeBufferPointer(ofType: Float16.self) { $0.prefix(count).map(Float.init) }
        case .int32: return a.withUnsafeBufferPointer(ofType: Int32.self) { $0.prefix(count).map(Float.init) }
        case .double: return a.withUnsafeBufferPointer(ofType: Double.self) { $0.prefix(count).map(Float.init) }
        default: return (0..<count).map { a[$0].floatValue }
        }
    }
}
