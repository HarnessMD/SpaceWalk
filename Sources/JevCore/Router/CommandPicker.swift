import Foundation

/// The command picker's answer for one request: what a small trained encoder read in it, on this Mac, in about 10 ms.
public struct PickerResult: Sendable, Equatable {
    /// The most likely catalog workflow, `none` aside, and its probability.
    public var bestId: String
    public var confidence: Double
    /// The probability that no catalog workflow fits.
    public var noneProbability: Double
    public var playProbability: Double = 0
    /// The probability that the request asks for several steps.
    public var multi: Double
    public enum RouteHead: Sendable, Equatable { case easy, plan, hard, none }
    public var routeHead: RouteHead?

    public mutating func readRoute(_ probabilities: [Float], hard: Float = 0.5, threshold: Double = 0.5) {
        guard probabilities.count == 4, probabilities.allSatisfy({ (0...1).contains($0) }) else { return }
        if probabilities[2] >= hard { routeHead = .hard }
        else if probabilities[1] > 0.5 { routeHead = .plan }
        else if confidence < threshold || noneProbability > confidence { routeHead = .some(.none) }
        else { routeHead = .easy }
    }
    /// The workflows most likely asked for anywhere in it, best first: a planner's candidates.
    public var shortlist: [String]
    /// Slot name → the words as said (an enum slot's canonical value when its tag carries one).
    public var slots: [String: String]
    /// Tokenizing and running the model.
    public var ms: Double

    public init(bestId: String, confidence: Double, noneProbability: Double, multi: Double, shortlist: [String], slots: [String: String], ms: Double) {
        self.bestId = bestId; self.confidence = confidence; self.noneProbability = noneProbability; self.multi = multi
        self.shortlist = shortlist; self.slots = slots; self.ms = ms
    }
}

/// A trained command picker. `pick` is synchronous and fast; call `prewarm` at launch.
public protocol CommandPicker: Sendable {
    var name: String { get }
    /// The labels and slot types the model was trained with.
    var schema: PickerSchema { get }
    /// Installed, but still warming up. A cold start is not a routing miss.
    var isLoading: Bool { get }
    func pick(_ text: String) throws -> PickerResult
    /// Loads and runs the model once, so the first request does not pay for it.
    func prewarm()
    func prepareClicks(_ elements: [Element])
    func click(_ request: String, elements: [Element]) -> String?
}

public extension CommandPicker {
    var isLoading: Bool { false }
    func prepareClicks(_ elements: [Element]) {}
    func click(_ request: String, elements: [Element]) -> String? { nil }
}

/// What travels with the picker: its labels (`labels.json`) and the training catalog's slot types, enum spoken forms
/// and one-line descriptions (`schema.json`, also the planner's prompt).
public struct PickerSchema: Sendable {
    /// The intent head's classes, `none` last.
    public var ids: [String]
    /// The tag head's classes: `O`, `B-<slot>`, `I-<slot>`, `B-<slot>=<value>` for an enum value.
    public var tags: [String]
    public var takesScreen = false
    public var requestLength: Int?
    public var hardThreshold: Float = 0.5
    public var maxLength: Int
    public var threshold: Double
    /// How many workflows the planner is shown: the run's `contract.json`, 12 for pass 1 and 16 from pass 2.
    public var shortlistSize = PickerPolicy.shortlistSize
    /// Workflow → slot name → slot type, in the catalog's order.
    public var slotTypes: [String: [(name: String, type: String)]]
    /// Workflow → slot → spoken form → canonical value.
    public var enums: [String: [String: [String: String]]]
    public var descriptions: [String: String]
    /// App names the training data used (`schema.json` `apps`), for a misheard name ("crome" is Chrome).
    public var apps: [String] = []

    public init(ids: [String], tags: [String], maxLength: Int, threshold: Double, slotTypes: [String: [(name: String, type: String)]] = [:],
                enums: [String: [String: [String: String]]] = [:], descriptions: [String: String] = [:]) {
        self.ids = ids; self.tags = tags; self.maxLength = maxLength; self.threshold = threshold
        self.slotTypes = slotTypes; self.enums = enums; self.descriptions = descriptions
    }

    /// `labels.json` (required) and `schema.json` (for the planner's prompt and enum values; optional).
    public init(labels: Data, schema: Data?) throws {
        guard let l = try JSONSerialization.jsonObject(with: labels) as? [String: Any],
              let ids = l["ids"] as? [String], let tags = l["tags"] as? [String] else {
            throw PickerTokenizer.LoadError.malformed("labels")
        }
        self.ids = ids; self.tags = tags
        maxLength = (l["max_len"] as? NSNumber)?.intValue ?? 48
        threshold = (l["none_threshold"] as? NSNumber)?.doubleValue ?? 0.5
        slotTypes = [:]; enums = [:]; descriptions = [:]
        guard let schema, let s = try JSONSerialization.jsonObject(with: schema) as? [String: Any] else { return }
        // Slot order is the Swift catalog's, which matches the training catalog's.
        for (id, slots) in (s["slots"] as? [String: [String: String]]) ?? [:] {
            let order = WorkflowCatalog.shared[id]?.slotNames.filter { slots[$0] != nil } ?? slots.keys.sorted()
            slotTypes[id] = order.map { ($0, slots[$0]!) }
        }
        enums = (s["enums"] as? [String: [String: [String: String]]]) ?? [:]
        descriptions = (s["desc"] as? [String: String]) ?? [:]
        apps = (s["apps"] as? [String]) ?? []
    }

    public var noneIndex: Int { ids.count }
}

extension PickerSchema {
    /// The slot words from the tag head: the first run of each slot. An enum tag carries its value itself.
    /// `offsets` are in Unicode scalars of `text`; an empty one is a special token.
    public func spans(text: String, offsets: [Range<Int>], tagIds: [Int]) -> [String: String] {
        let scalars = Array(text.unicodeScalars)
        var out: [String: String] = [:]
        var cur: (tag: String, start: Int, end: Int)?
        func close() {
            guard let c = cur else { return }
            let parts = c.tag.split(separator: "=", maxSplits: 1).map(String.init)
            let name = parts[0]
            if out[name] == nil {
                if parts.count == 2 {
                    out[name] = parts[1]
                } else if c.start < c.end, c.end <= scalars.count {
                    var s = String.UnicodeScalarView(); s.append(contentsOf: scalars[c.start..<c.end])
                    out[name] = String(s).trimmingCharacters(in: .whitespaces)
                }
            }
            cur = nil
        }
        for (place, t) in zip(offsets, tagIds) {
            guard !place.isEmpty, t >= 0, t < tags.count else { continue }
            let tag = tags[t]
            if tag == "O" { close(); continue }
            let pre = tag.first, name = String(tag.dropFirst(2))
            if pre == "B" || cur == nil || cur?.tag != name {
                close(); cur = (name, place.lowerBound, place.upperBound)
            } else {
                cur?.end = place.upperBound
            }
        }
        close()
        return out
    }
}

/// What the app does with a picker's answer.
public enum PickerDecision: Sendable, Equatable {
    /// One catalog workflow, sure enough, with every slot it takes in the form the registries take.
    case workflow(PlanStep)
    /// No catalog workflow fits: one "Failed:" line.
    case none
    /// Several steps: a planner chooses among these workflows.
    case multi([String])
    /// Not sure enough, or a slot could not be read: today's path decides. `why` is a token of ours.
    case unsure(String)

    public var token: String {
        switch self {
        case .workflow: "workflow"
        case .none: "none"
        case .multi: "multi"
        case .unsure(let why): "unsure:" + why
        }
    }
}

public enum PickerPolicy {
    /// The trained models' cut-off: an id below it, or a `none` below it, goes to today's path.
    public static let threshold = 0.5
    /// How many workflows the planner is shown, when the run does not say.
    public static let shortlistSize = 16
    /// Above it, the request has several steps.
    public static let multiThreshold = 0.5

    /// - Parameters:
    ///   - route: the router's answer for the same words, whose slots fill what the picker's tags missed. Optional.
    ///   - threshold: nil reads the run's own (`labels.json` `none_threshold`, 0.5).
    ///   - text: the words the picker read, for an app name its tags missed ("open crome").
    public static func decide(_ r: PickerResult, schema: PickerSchema, catalog: WorkflowCatalog, resolver: SlotResolver,
                              route: Route? = nil, threshold: Double? = nil, text: String? = nil) -> PickerDecision {
        let threshold = threshold ?? schema.threshold
        if r.routeHead == .plan || (r.routeHead == nil && r.multi > multiThreshold) {
            let ids = r.shortlist.filter { catalog[$0] != nil }
            return ids.isEmpty ? .unsure("multi_no_ids") : .multi(Array(ids.prefix(schema.shortlistSize)))
        }
        // `none` is the most likely class: nothing in the catalog fits.
        if r.noneProbability > r.confidence { return .none }
        guard r.confidence >= threshold else { return .unsure("low_confidence") }
        guard let entry = catalog[r.bestId] else { return .unsure("not_in_catalog") }
        var slots: [String: String] = [:]
        for name in entry.slotNames {
            if let said = r.slots[name], let value = canonical(said, id: entry.id, slot: name, type: entry.slotType(name) ?? "string",
                                                                schema: schema, resolver: resolver) {
                slots[name] = value
            } else if let routed = route?.shortlist.first(where: { $0.id == entry.id })?.slots[name] {
                // The router's own slot parser for this workflow, from the same words.
                slots[name] = routed
            } else if WorkflowRegistries.localRoutes.contains(entry.id), let said = r.slots[name], !said.isEmpty,
                      !["query", "text", "track"].contains(name) || SlotResolver.hasContent(said, query: name == "query") {
                // The route that runs it reads the request's words itself; the slot is only for the log.
                slots[name] = said
            } else if r.slots[name] == nil, entry.slotType(name) == "app-name", let text,
                      let app = untaggedApp(text, schema: schema, resolver: resolver) {
                slots[name] = app
            } else {
                return .unsure("slot:" + name)
            }
        }
        return .workflow(PlanStep(id: entry.id, slots: slots))
    }

    /// Words as said → the value the registries take, or nil when the words are not one.
    public static func canonical(_ said: String, id: String, slot: String, type: String, schema: PickerSchema, resolver: SlotResolver) -> String? {
        let words = said.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return nil }
        let norm = RouterWords(words).norm
        if type == "enum" {
            let forms = schema.enums[id]?[slot] ?? [:]
            let plain = norm.joined(separator: " ")
            if let value = forms[plain] { return value }
            // A value the tag carried is canonical already.
            if Set(forms.values).contains(words) { return words }
            return resolver.resolve(type: type, name: slot, said: words, norm: norm) ?? (forms.isEmpty ? words : nil)
        }
        if ["filename", "hostname", "URL-reference"].contains(type) {
            // "menu dot pdf" is menu.pdf.
            let dotted = words.replacingOccurrences(of: #"\s+dot\s+"#, with: ".", options: [.regularExpression, .caseInsensitive])
            return resolver.resolve(type: type, name: slot, said: dotted, norm: RouterWords(dotted).norm)
        }
        if let value = resolver.resolve(type: type, name: slot, said: words, norm: norm) { return value }
        if type == "app-name" { return closestApp(words, in: schema.apps, installed: Config.apps + resolver.apps) }
        return nil
    }

    /// Hesitations a speaker adds ("uh open crome"): never part of a command, and they throw the picker's tags off.
    public static let hesitations: Set<String> = ["uh", "uhh", "uhm", "um", "umm", "er", "erm", "ah", "hmm", "mm"]

    /// An app named somewhere in `text` that the tags missed: one to three words in a row that are an app's name,
    /// or close to one (a stricter cut-off than for tagged words).
    static func untaggedApp(_ text: String, schema: PickerSchema, resolver: SlotResolver) -> String? {
        let words = text.split(whereSeparator: \.isWhitespace).map { $0.lowercased().trimmingCharacters(in: .punctuationCharacters) }
        let names = schema.apps.map { ($0.lowercased(), $0) }
            + (Config.apps + resolver.apps).flatMap { [($0.name.lowercased(), $0.name), ($0.spoken.lowercased(), $0.name)] }
        var best: (name: String, score: Double)?
        for n in stride(from: min(3, words.count), through: 1, by: -1) {
            for start in 0...(words.count - n) {
                let span = words[start..<start + n].joined(separator: " ")
                for (key, name) in names where !key.isEmpty {
                    let score = key == span ? 1 : similarity(span, key)
                    if score >= 0.8, score > best?.score ?? 0 { best = (name, score) }
                }
            }
        }
        return best?.name
    }

    /// The request without its hesitations, for the picker.
    public static func withoutFillers(_ text: String) -> String {
        let words = text.split(whereSeparator: \.isWhitespace).filter {
            !hesitations.contains($0.lowercased().trimmingCharacters(in: .punctuationCharacters))
        }
        return words.isEmpty ? text : words.joined(separator: " ")
    }

    /// The app a misheard name most likely means, among the names the model was trained with and this Mac's apps
    /// (by name and by spoken name).
    static func closestApp(_ said: String, in apps: [String], installed: [Config.AppEntry] = []) -> String? {
        var name = said.lowercased()
        for suffix in [" app", " application"] where name.hasSuffix(suffix) { name.removeLast(suffix.count) }
        let names = apps.map { ($0.lowercased(), $0) } + installed.flatMap { [($0.name.lowercased(), $0.name), ($0.spoken.lowercased(), $0.name)] }
        if let exact = names.first(where: { $0.0 == name }) { return exact.1 }
        let best = names.map { ($0.1, similarity(name, $0.0)) }.max { $0.1 < $1.1 }
        return best.flatMap { $0.1 >= 0.72 ? $0.0 : nil }
    }

    /// 2 × the characters both have in order ÷ both lengths: close to Python's `difflib.SequenceMatcher.ratio`.
    public static func similarity(_ a: String, _ b: String) -> Double {
        let x = Array(a), y = Array(b)
        guard !x.isEmpty || !y.isEmpty else { return 1 }
        var row = [Int](repeating: 0, count: y.count + 1)
        for i in 0..<x.count {
            var diagonal = 0
            for j in 0..<y.count {
                let above = row[j + 1]
                row[j + 1] = x[i] == y[j] ? diagonal + 1 : max(row[j + 1], row[j])
                diagonal = above
            }
        }
        return 2 * Double(row[y.count]) / Double(x.count + y.count)
    }

    /// The route a plan is checked against: the picker's shortlist, with what the router read for the same ids.
    public static func route(_ ids: [String], from route: Route?, ms: Double) -> Route {
        let shortlist = ids.map { id in
            route?.shortlist.first { $0.id == id }.map { RouteCandidate(id: id, score: $0.score, slots: $0.slots, source: .shortlist, complete: $0.complete) }
                ?? RouteCandidate(id: id, score: 0, slots: [:], source: .shortlist, complete: false)
        }
        return Route(rule: nil, shortlist: shortlist, noneScore: 0, ms: ms)
    }
}

/// The planner's prompt, exactly as it was trained (ml-train `swtrain/prompts.py`).
public enum PlannerPrompt {
    public static let instruction = "Pick the workflow for each step of the request. "
        + "Reply with one JSON line per step, or {\"id\":\"none\"} if nothing fits."

    public static func signature(_ id: String, schema: PickerSchema, catalog: WorkflowCatalog) -> String {
        let names = schema.slotTypes[id]?.map(\.name) ?? catalog[id]?.slotNames ?? []
        return "\(id)(\(names.joined(separator: ", ")))"
    }

    public static func text(_ request: String, candidates: [String], schema: PickerSchema, catalog: WorkflowCatalog) -> String {
        let lines = candidates.map { "\(signature($0, schema: schema, catalog: catalog)) - \(schema.descriptions[$0] ?? "")" }
        let context = schema.takesScreen ? ModelScreen.prompt(request, snapshot: RequestTimeline.current?.context?.snapshot()) : []
        return instruction + "\nWorkflows:\n" + (lines + context).joined(separator: "\n") + "\nRequest: " + request
    }

    /// Slot names for each candidate, for the model's id-and-slot-name constraint.
    public static func slotNames(_ candidates: [String], schema: PickerSchema, catalog: WorkflowCatalog) -> [String: [String]] {
        Dictionary(candidates.map { ($0, schema.slotTypes[$0]?.map(\.name) ?? catalog[$0]?.slotNames ?? []) }, uniquingKeysWith: { a, _ in a })
    }
}
