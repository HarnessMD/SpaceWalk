import Foundation
import JevCore
import JevMac

/// `jev-cua local-model`: times the on-device planner model. It loads the model, asks it N requests from a file of
/// cases and prints where the time went. Nothing is sent anywhere, and no answer is acted on.
enum LocalModelCommand {
    struct Case: Decodable {
        var prompt: String
        var allowed: [String]
        var slots: [String: [String]]?
    }

    static let defaultCases = "fixtures/local-model/cases.jsonl"

    static func run(_ args: Args) async throws {
        var config = LocalModelConfig.resolve()
        func url(_ name: String) -> URL? { args.string(name).map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) } }
        if let model = url("model") { config.modelDirectory = model }
        if args.string("adapter") == "none" { config.adapterDirectory = nil } else if let adapter = url("adapter") { config.adapterDirectory = adapter }
        if let python = url("python") { config.python = python }
        if let helper = url("helper") { config.helperScript = helper }
        let runs = max(1, args.int("runs", default: 50)), gap = args.int("gap-ms", default: 0)
        let keydown = args.flag("keydown"), asJSON = args.flag("json")
        let cases = try loadCases(args.string("cases") ?? defaultCases)

        let timeline = args.flag("timeline")
        let log: LocalModelLog = { event, fields in
            FileHandle.standardError.write(Data("\(event) \(JSONValue.object(fields).canonicalJSON())\n".utf8))
        }
        let model = HelperLocalModel(config: config, log: timeline ? log : nil)
        defer { model.shutdown() }

        let load = try await model.load()
        let prefix = commonPrefix(cases.map(\.prompt))
        let prewarm = try await model.prewarm(prefix: prefix)

        var firstToken: [Double] = [], firstId: [Double] = [], firstStep: [Double] = [], total: [Double] = [], keydownMs: [Double] = []
        var promptTokens = 0, cachedTokens = 0, outTokens = 0, illegal = 0, repaired = 0, none = 0
        for i in 0..<runs {
            let item = cases[i % cases.count]
            if gap > 0 { try await Task.sleep(for: .milliseconds(gap)) }
            if keydown { keydownMs.append(try await model.prewarm(prefix: prefix).totalMs) }
            let reply = try await model.generate(prompt: item.prompt, allowedIds: item.allowed, options: LocalModelOptions(slots: item.slots ?? [:]))
            let t = reply.timeline
            // Both on this process's clock: what a caller waits. The model's own split gives the offsets after the first token.
            let first = t.firstTokenMs ?? t.totalMs, onModel = t.model["first_token"] ?? 0
            firstToken.append(first)
            firstId.append(first + (t.model["first_id"] ?? onModel) - onModel)
            firstStep.append(first + (t.model["first_step"] ?? onModel) - onModel)
            total.append(t.totalMs)
            promptTokens += t.promptTokens; cachedTokens += t.cachedTokens; outTokens += t.outTokens
            let legal = Set(item.allowed)
            illegal += reply.steps.contains { $0.id != "none" && !legal.contains($0.id) } || reply.steps.isEmpty ? 1 : 0
            repaired += reply.repaired ? 1 : 0
            none += reply.steps.first?.id == "none" ? 1 : 0
        }

        let cancel = try await cancelCheck(model, cases[0])
        let memory = try await model.memory()

        let n = Double(runs)
        let summary: [String: JSONValue] = [
            "model": .string(config.modelDirectory.lastPathComponent),
            "adapter": config.adapterDirectory.map { JSONValue.string($0.lastPathComponent) } ?? .null,
            "runs": .number(n), "gap_ms": .number(Double(gap)), "keydown": .bool(keydown),
            "cold_load_ms": .number(load.coldMs.rounded()),
            "cold_load_stages": .object(load.stages.mapValues { JSONValue.number($0.rounded()) }),
            "first_prewarm_ms": .number(prewarm.totalMs.rounded()), "prefix_tokens": .number(Double(prewarm.promptTokens)),
            "keydown_prewarm_ms_p50": keydownMs.isEmpty ? .null : .number(percentile(keydownMs, 50)),
            "first_token_ms_p50": .number(percentile(firstToken, 50)), "first_token_ms_p95": .number(percentile(firstToken, 95)),
            "first_id_ms_p50": .number(percentile(firstId, 50)), "first_id_ms_p95": .number(percentile(firstId, 95)),
            "first_step_ms_p50": .number(percentile(firstStep, 50)), "first_step_ms_p95": .number(percentile(firstStep, 95)),
            "total_ms_p50": .number(percentile(total, 50)), "total_ms_p95": .number(percentile(total, 95)),
            "prompt_tokens_mean": .number((Double(promptTokens) / n).rounded()), "cached_tokens_mean": .number((Double(cachedTokens) / n).rounded()),
            "out_tokens_mean": .number((Double(outTokens) / n * 10).rounded() / 10),
            "answers_outside_allowed": .number(Double(illegal)), "answers_repaired": .number(Double(repaired)), "answers_none": .number(Double(none)),
            "cancel_ms": cancel.map { JSONValue.number($0.rounded()) } ?? .null,
            "memory_footprint_mb": memory.footprintMB.map { JSONValue.number($0.rounded()) } ?? .null,
            "memory_resident_peak_mb": .number(memory.residentPeakMB.rounded()),
            "gpu_active_mb": .number(memory.gpuActiveMB.rounded()), "gpu_peak_mb": .number(memory.gpuPeakMB.rounded()),
            "gpu_cache_mb": .number(memory.gpuCacheMB.rounded()),
        ]
        if asJSON { print(JSONValue.object(summary).canonicalJSON()); return }

        func ms(_ key: String) -> String { summary[key]?.doubleValue.map { String(Int($0)) } ?? "-" }
        let stages = load.stages.sorted { $0.key < $1.key }.map { "\($0.key.replacingOccurrences(of: "_ms", with: "")) \(Int($0.value))" }.joined(separator: ", ")
        print("""
        model            \(config.modelDirectory.lastPathComponent)\(config.adapterDirectory.map { " + \($0.lastPathComponent)" } ?? " (no adapter)")
        cold load        \(ms("cold_load_ms")) ms  (\(stages))
        first prewarm    \(ms("first_prewarm_ms")) ms  (\(ms("prefix_tokens")) prefix tokens kept)
        requests         \(runs)\(gap > 0 ? ", \(gap) ms apart" : ", back to back")\(keydown ? ", prewarm on key-down p50 \(ms("keydown_prewarm_ms_p50")) ms" : "")
        prompt           \(ms("prompt_tokens_mean")) tokens, \(ms("cached_tokens_mean")) cached; answer \(summary["out_tokens_mean"]?.doubleValue ?? 0) tokens
        first token      p50 \(ms("first_token_ms_p50")) ms   p95 \(ms("first_token_ms_p95")) ms
        first id known   p50 \(ms("first_id_ms_p50")) ms   p95 \(ms("first_id_ms_p95")) ms
        first step done  p50 \(ms("first_step_ms_p50")) ms   p95 \(ms("first_step_ms_p95")) ms
        whole answer     p50 \(ms("total_ms_p50")) ms   p95 \(ms("total_ms_p95")) ms
        answers          \(illegal) outside the allowed ids, \(repaired) repaired, \(none) none
        cancel           \(cancel.map { "stopped \(Int($0)) ms after the cancel" } ?? "the answer ended before the cancel")
        memory           \(ms("memory_footprint_mb")) MB footprint, \(ms("memory_resident_peak_mb")) MB resident peak; GPU \(ms("gpu_active_mb")) MB active, \(ms("gpu_peak_mb")) MB peak, \(ms("gpu_cache_mb")) MB kept for reuse
        """)
    }

    /// Starts an answer that would run long and cancels it 40 ms in. Returns how long the cancel took to land, or nil when the answer had already ended.
    static func cancelCheck(_ model: HelperLocalModel, _ item: Case) async throws -> Double? {
        let task = Task {
            try await model.generate(prompt: item.prompt, allowedIds: item.allowed,
                                     options: LocalModelOptions(allowNone: false, maxTokens: 600, maxSteps: 40, maxValueTokens: 600))
        }
        try await Task.sleep(for: .milliseconds(40))
        let cancelled = Mono.now()
        task.cancel()
        do { _ = try await task.value; return nil } catch is CancellationError { return (Mono.now() - cancelled) * 1000 }
    }

    static func loadCases(_ path: String) throws -> [Case] {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
            throw UsageError("no cases at \(path): pass --cases <file>, JSON lines of {\"prompt\", \"allowed\", \"slots\"}")
        }
        let cases = try text.split(separator: "\n").map { try JSONDecoder().decode(Case.self, from: Data($0.utf8)) }
        guard !cases.isEmpty else { throw UsageError("\(path) holds no cases") }
        return cases
    }

    /// The words every prompt starts with, cut back to the end of a line.
    static func commonPrefix(_ prompts: [String]) -> String? {
        guard var prefix = prompts.first else { return nil }
        for prompt in prompts.dropFirst() { prefix = prefix.commonPrefix(with: prompt) }
        guard let newline = prefix.lastIndex(of: "\n") else { return nil }
        return String(prefix[...newline])
    }

    static func percentile(_ values: [Double], _ p: Double) -> Double {
        let sorted = values.sorted()
        return sorted[min(sorted.count - 1, Int(p / 100 * Double(sorted.count)))].rounded()
    }
}
