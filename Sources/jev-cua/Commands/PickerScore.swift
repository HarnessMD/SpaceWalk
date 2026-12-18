import CoreML
import Foundation
import JevCore
import JevMac

/// `jev-cua picker-score <testset.jsonl>`: scores the trained command picker end to end, as the app would decide, on a
/// test set. A dry run: no look at the screen, no click, no hosted call. Requests the picker leaves to today's path
/// are scored by the router's rules alone; what the rules cannot answer would go to the hosted model and is counted
/// as such, not scored.
enum PickerScore {
    struct Line: Decodable {
        var utterance: String
        var expected_id: String
        var slots: [String: JSONValue]?
        var weight: Double?
        var source: String?
    }

    struct Row: Encodable {
        var utterance: String, expected: String, path: String, got: String, idOK: Bool, slotsOK: Bool
        var p: Double, none: Double, multi: Double, ms: Double, why: String
        var gotSlots: [String: String], expectedSlots: [String: String], saidSlots: [String: String] = [:]
    }

    static func run(_ args: Args) async throws {
        if args.flag("check") { return try check(args) }
        guard let file = args.positional.first else { throw UsageError("usage: jev-cua picker-score <testset.jsonl> [--model D] [--threshold F] [--planner] [--cpu] [--json] [--wrong F]") }
        var config = PickerConfig.resolve()
        if let dir = args.string("model") { config.directory = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath, isDirectory: true) }
        guard config.isInstalled else { throw UsageError("no picker model in \(config.directory.path): Picker.mlpackage, labels.json and tokenizer/tokenizer.json are needed") }
        let began = Mono.now()
        let picker = try CoreMLCommandPicker(config: config, computeUnits: args.flag("cpu") ? .cpuOnly : .cpuAndNeuralEngine)
        let loadMs = (Mono.now() - began) * 1000
        picker.prewarm()
        let threshold = Double(args.string("threshold") ?? "") ?? picker.schema.threshold
        let planner: LocalModelPlanner? = args.flag("planner") ? LocalModelPlanner.installed(picker: picker) : nil
        if args.flag("planner"), planner == nil { FileHandle.standardError.write(Data("picker-score: the local planner is not installed; multi-step lines fall back\n".utf8)) }
        if let planner { await planner.prewarm() }

        let lines = try String(contentsOfFile: file, encoding: .utf8).split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .map { try JSONDecoder().decode(Line.self, from: Data($0.utf8)) }
        let router = Router.shared, catalog = router.catalog
        // No look at the screen: a neutral one, so a workflow that only fits a particular app is not ruled out.
        let screen = ScreenContext(bundleId: "", appName: "", editableFocus: false)
        let resolver = SlotResolver()
        var rows: [Row] = []
        var decideMs: [Double] = [], modelMs: [Double] = [], plannerMs: [Double] = []
        for line in lines {
            let start = Mono.now()
            let r = try picker.pick(line.utterance)
            var decision = PickerPolicy.decide(r, schema: picker.schema, catalog: catalog, resolver: resolver, threshold: threshold)
            if case .unsure(let why) = decision, why.hasPrefix("slot:") {
                decision = PickerPolicy.decide(r, schema: picker.schema, catalog: catalog, resolver: resolver,
                                               route: router.route(line.utterance, screen: screen), threshold: threshold)
            }
            decideMs.append((Mono.now() - start) * 1000); modelMs.append(r.ms)
            let expectedSlots = (line.slots ?? [:]).mapValues(Self.text)
            var row = Row(utterance: line.utterance, expected: line.expected_id, path: "", got: "", idOK: false, slotsOK: false,
                          p: r.confidence, none: r.noneProbability, multi: r.multi, ms: r.ms, why: decision.token, gotSlots: [:], expectedSlots: expectedSlots)
            // The test set keeps dates and durations as said ("in forty minutes"); the app resolves them to a time. A slot
            // counts when either form matches.
            func got(_ path: String, _ id: String, _ slots: [String: String], said: [String: String] = [:]) {
                row.path = path; row.got = id; row.gotSlots = slots; row.saidSlots = said
                row.idOK = id == line.expected_id
                row.slotsOK = row.idOK && expectedSlots.allSatisfy { same(slots[$0.key], $0.value) || same(said[$0.key], $0.value) }
            }
            switch decision {
            case .workflow(let step): got("picker", step.id, step.slots, said: r.slots)
            case .none: got("picker", "none", [:])
            case .multi(let ids):
                if let planner {
                    let route = PickerPolicy.route(ids, from: router.route(line.utterance, screen: screen), ms: 0)
                    let t = Mono.now()
                    let steps = (try? await planner.plan(line.utterance, shortlist: route, screen: ScreenSummary(app: "", bundleId: ""))) ?? []
                    plannerMs.append((Mono.now() - t) * 1000)
                    row.ms += plannerMs.last!
                    if steps.isEmpty { fallback(line.utterance, screen) } else if steps.count == 1 { got("local_planner", steps[0].id, steps[0].slots) } else { got("local_planner", steps.map(\.id).joined(separator: "+"), [:]) }
                } else {
                    fallback(line.utterance, screen)
                }
            case .unsure:
                fallback(line.utterance, screen)
            }
            func fallback(_ words: String, _ screen: ScreenContext) {
                // Today's path, without a screen: the router's whole-command rule, else the hosted model (not scored).
                if let rule = router.route(words, screen: screen).rule { got("router_rule", rule.id, rule.slots) } else { row.path = "hosted"; row.got = "?" }
            }
            rows.append(row)
        }
        report(rows, catalog: catalog, decideMs: decideMs, modelMs: modelMs, plannerMs: plannerMs, loadMs: loadMs, threshold: threshold, json: args.flag("json"))
        if let wrong = args.string("wrong") {
            let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let text = try rows.filter { !$0.slotsOK }.map { String(decoding: try enc.encode($0), as: UTF8.self) }.joined(separator: "\n")
            try (text + "\n").write(toFile: wrong, atomically: true, encoding: .utf8)
        }
    }

    /// The checks ml-train's INTEGRATION.md asks for: token ids equal to `picker/examples.json`, and the same id as
    /// PyTorch on `picker/reference.json`.
    static func check(_ args: Args) throws {
        var config = PickerConfig.resolve()
        if let dir = args.string("model") { config.directory = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath, isDirectory: true) }
        let picker = try CoreMLCommandPicker(config: config, computeUnits: args.flag("cpu") ? .cpuOnly : .cpuAndNeuralEngine)
        let folder = config.pickerFolder
        var failures = 0
        if let data = try? Data(contentsOf: folder.appendingPathComponent("examples.json")),
           let examples = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            for e in examples {
                guard let request = e["request"] as? String, let ids = e["input_ids"] as? [Int] else { continue }
                let line = e["context_line"] as? String
                let got = picker.tokenizer.encode(request, length: picker.schema.maxLength, requestLength: picker.schema.requestLength, screen: line)
                let real = got.ids.prefix(Int(got.mask.reduce(0, +))).map(Int.init)
                let offsets = (e["offsets"] as? [[Int]]) ?? []
                let gotOffsets = got.offsets.prefix(offsets.count).map { [$0.lowerBound, $0.upperBound] }
                let r = try picker.pick(request, screen: line)
                let ok = real == ids && (offsets.isEmpty || offsets == gotOffsets) && r.bestId == (e["best_id"] as? String)
                if !ok { failures += 1 }
                print("\(ok ? "ok  " : "FAIL") tokens \(real == ids ? "same" : "differ") offsets \(offsets == gotOffsets ? "same" : "differ") id \(r.bestId) p \(String(format: "%.3f", r.confidence)) slots \(r.slots.keys.sorted())")
                if real != ids { print("     want \(ids)\n     got  \(real)") }
            }
        }
        if let data = try? Data(contentsOf: folder.appendingPathComponent("reference.json")),
           let refs = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            var same = 0, worst = 0.0
            for r in refs {
                guard let u = r["u"] as? String, let id = r["id"] as? String else { continue }
                let ctx = r["ctx"] as? [String: Any]
                let line = ModelScreen.line(app: ctx?["app"] as? String, title: ctx?["title"] as? String, focus: ctx?["focus"] as? String)
                let got = try picker.pick(u, screen: line)
                let answer = got.noneProbability > got.confidence || got.confidence < picker.schema.threshold ? "none" : got.bestId
                if answer == id { same += 1 } else { print("reference differs: want \(id) got \(answer) (p \(String(format: "%.3f", got.confidence)))") }
                if let p = (r["confidence"] as? NSNumber)?.doubleValue, answer == id { worst = max(worst, abs(p - got.confidence)) }
            }
            print("reference: \(same)/\(refs.count) same id as PyTorch, largest confidence gap \(String(format: "%.4f", worst))")
            failures += refs.count - same
        }
        if failures > 0 { throw UsageError("picker check: \(failures) differences") }
    }

    static func text(_ v: JSONValue) -> String {
        switch v {
        case .string(let s): return s
        case .number(let n): return n == n.rounded() ? String(Int(n)) : String(n)
        case .bool(let b): return b ? "on" : "off"
        default: return v.canonicalJSON()
        }
    }

    /// The scorer's comparison (ml-train `normalize.same`): numbers as numbers, text without case, articles or end marks.
    static func same(_ got: String?, _ want: String) -> Bool {
        guard let got else { return false }
        func plain(_ s: String) -> String {
            var t = s.lowercased().replacingOccurrences(of: "\u{2019}", with: "'").trimmingCharacters(in: .whitespaces)
            t = t.trimmingCharacters(in: CharacterSet(charactersIn: "\"'.,!?;:\u{201C}\u{201D}"))
            var words = t.split(separator: " ").map(String.init)
            while let first = words.first, ["the", "a", "an", "my", "our", "this", "that"].contains(first) { words.removeFirst() }
            return words.joined(separator: " ")
        }
        if let a = Double(got), let b = Double(want) { return a == b }
        return plain(got) == plain(want)
    }

    static func report(_ rows: [Row], catalog: WorkflowCatalog, decideMs: [Double], modelMs: [Double], plannerMs: [Double], loadMs: Double, threshold: Double, json: Bool) {
        func pct(_ a: Int, _ b: Int) -> Double { b == 0 ? 0 : (Double(a) * 1000 / Double(b)).rounded() / 10 }
        func quantile(_ xs: [Double], _ q: Double) -> Double {
            let s = xs.sorted(); guard !s.isEmpty else { return 0 }
            return (s[min(s.count - 1, Int(Double(s.count - 1) * q + 0.5))] * 100).rounded() / 100
        }
        let n = rows.count
        let byPicker = rows.filter { $0.path == "picker" }, byPlanner = rows.filter { $0.path == "local_planner" }
        let byRule = rows.filter { $0.path == "router_rule" }, hosted = rows.filter { $0.path == "hosted" }
        let local = rows.filter { $0.path != "hosted" }
        let top = rows.filter { (catalog[$0.expected]?.rank ?? 0) > 0 }
        let none = rows.filter { $0.expected == "none" }
        let why = Dictionary(grouping: rows.filter { $0.path == "hosted" || $0.path == "router_rule" }, by: \.why).mapValues(\.count)
        let out: [String: JSONValue] = [
            "lines": .number(Double(n)), "threshold": .number(threshold), "load_ms": .number(loadMs.rounded()),
            "decided_on_mac_pct": .number(pct(local.count, n)),
            "picker": .object(["share_pct": .number(pct(byPicker.count, n)), "id_pct": .number(pct(byPicker.filter(\.idOK).count, byPicker.count)),
                               "id_slots_pct": .number(pct(byPicker.filter(\.slotsOK).count, byPicker.count))]),
            "local_planner": .object(["share_pct": .number(pct(byPlanner.count, n)), "id_pct": .number(pct(byPlanner.filter(\.idOK).count, byPlanner.count))]),
            "router_rule_fallback": .object(["share_pct": .number(pct(byRule.count, n)), "id_pct": .number(pct(byRule.filter(\.idOK).count, byRule.count))]),
            "hosted_fallback_pct": .number(pct(hosted.count, n)),
            "end_to_end_local": .object(["id_pct_of_all": .number(pct(local.filter(\.idOK).count, n)),
                                         "id_slots_pct_of_all": .number(pct(local.filter(\.slotsOK).count, n)),
                                         "wrong_on_mac_pct_of_all": .number(pct(local.filter { !$0.idOK }.count, n))]),
            "top_list": .object(["lines": .number(Double(top.count)), "id_pct_of_all": .number(pct(top.filter(\.idOK).count, top.count)),
                                 "hosted_pct": .number(pct(top.filter { $0.path == "hosted" }.count, top.count))]),
            "none_lines": .object(["lines": .number(Double(none.count)), "failed_line_pct": .number(pct(none.filter { $0.got == "none" }.count, none.count))]),
            "falls_back_why": .object(why.mapValues { .number(Double($0)) }),
            "decide_ms": .object(["p50": .number(quantile(decideMs, 0.5)), "p95": .number(quantile(decideMs, 0.95))]),
            "model_ms": .object(["p50": .number(quantile(modelMs, 0.5)), "p95": .number(quantile(modelMs, 0.95))]),
            "local_planner_ms": .object(["p50": .number(quantile(plannerMs, 0.5)), "p95": .number(quantile(plannerMs, 0.95)), "n": .number(Double(plannerMs.count))]),
        ]
        if json { print(JSONValue.object(out).canonicalJSON()); return }
        print("""
        picker-score: \(n) lines, threshold \(threshold), model loaded in \(Int(loadMs)) ms
          decided on the Mac   \(pct(local.count, n))%  (picker \(pct(byPicker.count, n))%, local planner \(pct(byPlanner.count, n))%, router rule \(pct(byRule.count, n))%)
          picker               id \(pct(byPicker.filter(\.idOK).count, byPicker.count))%, id+slots \(pct(byPicker.filter(\.slotsOK).count, byPicker.count))% of what it decided
          router rule fallback id \(pct(byRule.filter(\.idOK).count, byRule.count))%
          hosted fallback      \(pct(hosted.count, n))% of lines (not scored)
          end to end on Mac    id right \(pct(local.filter(\.idOK).count, n))%, id+slots \(pct(local.filter(\.slotsOK).count, n))%, wrong \(pct(local.filter { !$0.idOK }.count, n))% of all lines
          Top list             \(top.count) lines, id right on Mac \(pct(top.filter(\.idOK).count, top.count))%, hosted \(pct(top.filter { $0.path == "hosted" }.count, top.count))%
          none lines           \(none.count), one Failed line for \(pct(none.filter { $0.got == "none" }.count, none.count))%
          falls back because   \(why.sorted { $0.value > $1.value }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))
          decide ms            p50 \(quantile(decideMs, 0.5)), p95 \(quantile(decideMs, 0.95)) (model alone p50 \(quantile(modelMs, 0.5)))
          local planner ms     p50 \(quantile(plannerMs, 0.5)), p95 \(quantile(plannerMs, 0.95)) over \(plannerMs.count) requests (whole answer)
        """)
    }
}
