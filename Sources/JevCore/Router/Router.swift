import Foundation
import NaturalLanguage

/// One workflow the router thinks the words may be asking for.
public struct RouteCandidate: Sendable, Equatable {
    public enum Source: String, Sendable { case rule, shortlist }
    public var id: String
    /// Rule matches score 1. Shortlist scores are the closeness of the words to the workflow's examples, 0 to 1.
    public var score: Double
    /// Slot name → value. Text slots hold the user's words as said; typed slots a canonical value.
    public var slots: [String: String]
    public var source: Source
    /// Every slot the workflow takes has a value.
    public var complete: Bool
}

/// The router's answer for one request: a confident rule match if there is one, and a shortlist for a planner.
public struct Route: Sendable {
    /// One rule matched the whole command, with every slot filled, for a workflow that needs no model.
    public var rule: RouteCandidate?
    /// Up to `Router.shortlistSize` compatible workflows, best first. Rule matches come first.
    public var shortlist: [RouteCandidate]
    /// How likely it is that no catalog workflow fits: 1 minus the best score.
    public var noneScore: Double
    public var ms: Double
}

/// Spoken request → catalog workflow ids with slots and scores, on this Mac, in a few milliseconds.
/// Tier A: whole-command rules with app, host and focus constraints. Tier B: a lexical shortlist over the
/// catalog's examples. It never looks at the screen's text and never calls a model.
public final class Router: Sendable {
    public static let shortlistSize = 12
    public static let noneId = "none"

    public let catalog: WorkflowCatalog
    let rules: [RouterRule]
    /// Normalized catalog example → (workflow, example number), for workflows without slots.
    let exact: [String: [(id: String, example: Int)]]
    let index: LexicalIndex
    /// Apple's on-device sentence embeddings of the examples, when asked for and available. Blended into tier B.
    let semantic: SemanticIndex?
    /// Words that name each workflow's app ("spotify", "gmail"), for a small lift when the request names it.
    let appWords: [String: Set<String>]

    public init(catalog: WorkflowCatalog = .shared, embeddings: Bool = false) {
        self.catalog = catalog
        var rules: [RouterRule] = []
        for (id, templates) in RouterRules.templates.sorted(by: { $0.key < $1.key }) {
            for t in templates { if let r = RouterRule.compile(id: id, template: t, entry: catalog[id]) { rules.append(r) } }
        }
        self.rules = rules
        var exact: [String: [(String, Int)]] = [:]
        var examples: [(id: String, words: [String])] = []
        for entry in catalog.entries {
            for say in entry.say {
                let words = Self.words(say).norm
                if entry.slots.isEmpty { exact[words.joined(separator: " "), default: []].append((entry.id, examples.count)) }
                examples.append((entry.id, words))
            }
        }
        self.exact = exact.mapValues { $0.map { (id: $0.0, example: $0.1) } }
        self.index = LexicalIndex(examples)
        var texts: [String] = []
        for entry in catalog.entries { for say in entry.say { texts.append(Self.words(say).norm.joined(separator: " ")) } }
        self.semantic = embeddings ? SemanticIndex(texts) : nil
        self.appWords = Dictionary(catalog.entries.map { ($0.id, Self.appWords($0.app)) }, uniquingKeysWith: { a, _ in a })
    }

    static func appWords(_ app: String) -> Set<String> {
        switch app {
        case "Chrome / Safari": return ["chrome", "safari"]
        case "Focused editor", "macOS", "Screenshot", "Clock": return []
        case "Visual Studio Code": return ["code"]
        default: return [app.lowercased().split(separator: " ").last.map(String.init) ?? ""]
        }
    }

    /// The shared router, built on first use (about 10–20 ms). `warm()` builds it ahead of the first request.
    public static let shared = Router()
    public static func warm() { _ = shared.rules.count }

    static func words(_ raw: String) -> RouterWords { RouterWords(SpokenCommand.shortcut(raw)) }

    public func route(_ raw: String, screen: ScreenContext, apps: [Config.AppEntry] = [], now: Date = Date(), timeZone: TimeZone = .current) -> Route {
        route(raw, screen: screen, resolver: SlotResolver(now: now, timeZone: timeZone, apps: apps), excluding: nil)
    }

    /// `excluding` leaves one catalog example out of both tiers, to test on the catalog without testing it on itself.
    func route(_ raw: String, screen: ScreenContext, resolver: SlotResolver, excluding: Int?) -> Route {
        let start = Mono.now()
        let words = Self.words(raw)
        let matches = ruleMatches(words, screen: screen, resolver: resolver, excluding: excluding)
        var shortlist = matches.map(\.candidate)
        var seen = Set(shortlist.map(\.id))

        // Tier A: one best rule, all slots filled, no model needed.
        var rule: RouteCandidate?
        if let best = matches.first, best.candidate.complete, catalog[best.candidate.id]?.needs == "none" {
            let rivals = matches.filter { $0.specificity == best.specificity && $0.candidate.id != best.candidate.id }
            if rivals.isEmpty { rule = best.candidate }
        }

        // Tier B: the closest examples.
        let semanticScores = semantic?.scores(words.norm.joined(separator: " "))
        let said = Set(words.norm.map(LexicalIndex.stem))
        for (id, score, example) in index.rank(words.norm, excluding: excluding, blend: semanticScores) {
            guard shortlist.count < Self.shortlistSize else { break }
            guard !seen.contains(id), let entry = catalog[id], !(entry.strict && !screen.satisfies(entry.scope)) else { continue }
            var bonus = 0.0
            if entry.scope != "any", screen.satisfies(entry.scope) { bonus = 0.05 }
            if let named = appWords[id], !named.isDisjoint(with: said) { bonus += 0.1 }
            let slots = guessSlots(entry, words, example: index.examples[example].words, resolver: resolver)
            shortlist.append(RouteCandidate(id: id, score: min(1, score + bonus), slots: slots, source: .shortlist,
                                            complete: Set(slots.keys).isSuperset(of: entry.slotNames)))
            seen.insert(id)
        }
        shortlist.sort { ($0.source == .rule ? 2 : $0.score) > ($1.source == .rule ? 2 : $1.score) }
        let top = shortlist.first?.score ?? 0
        return Route(rule: rule, shortlist: Array(shortlist.prefix(Self.shortlistSize)), noneScore: max(0, 1 - top), ms: (Mono.now() - start) * 1000)
    }

    /// "dictate …" and "take dictation …" keep every word, commands included: the request is not split into clauses.
    public func keepsWhole(_ goal: String) -> Bool {
        let words = Self.words(goal)
        guard let first = words.norm.first, first == "dictate" || first == "take" else { return false }
        let anywhere = ScreenContext(bundleId: "", editableFocus: true)
        return ruleMatches(words, screen: anywhere, resolver: SlotResolver(), excluding: nil).first?.candidate.id == "edit.dictate"
    }

    // MARK: Tier A

    struct RuleMatch {
        var candidate: RouteCandidate
        var specificity: Int
    }

    func ruleMatches(_ words: RouterWords, screen: ScreenContext, resolver: SlotResolver, excluding: Int?) -> [RuleMatch] {
        guard !words.norm.isEmpty else { return [] }
        var out: [RuleMatch] = []
        func fits(_ entry: WorkflowCatalog.Entry) -> Bool { !entry.strict || screen.satisfies(entry.scope) }
        func bonus(_ entry: WorkflowCatalog.Entry) -> Int { entry.scope != "any" && screen.satisfies(entry.scope) ? 1 : 0 }

        let phrase = words.norm.joined(separator: " ")
        for hit in exact[phrase] ?? [] where hit.example != excluding {
            guard let entry = catalog[hit.id], fits(entry), !out.contains(where: { $0.candidate.id == hit.id }) else { continue }
            out.append(RuleMatch(candidate: RouteCandidate(id: hit.id, score: 1, slots: [:], source: .rule, complete: true),
                                 specificity: words.norm.count * 2 + bonus(entry)))
        }

        let text = phrase + " "
        let ns = text as NSString
        // Where each token starts, in UTF-16 offsets, to map a group back to tokens.
        var starts: [Int] = [], offset = 0
        for t in words.norm { starts.append(offset); offset += (t as NSString).length + 1 }
        func tokenRange(_ r: NSRange) -> (Int, Int)? {
            guard r.location != NSNotFound, r.length > 0, let a = starts.firstIndex(of: r.location) else { return nil }
            let end = r.location + r.length - 1   // the space after the last token
            guard let b = starts.lastIndex(where: { $0 < end }) else { return nil }
            return (a, b)
        }
        for rule in rules {
            guard let entry = catalog[rule.id], fits(entry),
                  let m = rule.regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { continue }
            var slots = rule.fixed, ok = true, typed = 0
            for (i, name) in rule.groups.enumerated() {
                guard let (a, b) = tokenRange(m.range(at: i + 1)) else { ok = false; break }
                let type = entry.slotType(name) ?? "string"
                var value: String?
                if name == "place" {
                    let place = words.norm[a...b].joined(separator: " ")
                    value = RouterRules.places.contains(place) ? place : nil
                } else {
                    value = resolver.resolve(type: type, name: name, said: words.original(a, b), norm: Array(words.norm[a...b]))
                }
                guard let value else { ok = false; break }
                if !["string", "literal-text", "description", "contact", "filename", "folder-name", "place"].contains(type) { typed += 1 }
                slots[name] = value
            }
            guard ok else { continue }
            if rule.id == "edit.type", let text = slots["text"], BrowserEditWorkflow.namesTarget(text) { continue }
            let specificity = rule.literals * 2 + typed + bonus(entry)
            let candidate = RouteCandidate(id: rule.id, score: 1, slots: slots, source: .rule,
                                           complete: Set(slots.keys).isSuperset(of: entry.slotNames))
            if let i = out.firstIndex(where: { $0.candidate.id == rule.id }) {
                if out[i].specificity < specificity { out[i] = RuleMatch(candidate: candidate, specificity: specificity) }
            } else {
                out.append(RuleMatch(candidate: candidate, specificity: specificity))
            }
        }
        return out.sorted { $0.specificity != $1.specificity ? $0.specificity > $1.specificity : $0.candidate.id < $1.candidate.id }
    }

    // MARK: Tier B slots

    /// For a one-slot workflow: the words that differ from its closest example are the slot.
    func guessSlots(_ entry: WorkflowCatalog.Entry, _ words: RouterWords, example: [String], resolver: SlotResolver) -> [String: String] {
        guard entry.slots.count == 1, !words.norm.isEmpty else { return [:] }
        let a = words.norm, b = example
        // Longest common subsequence, to find the request's words that are not in the example.
        var dp = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            for j in stride(from: b.count - 1, through: 0, by: -1) {
                dp[i][j] = a[i] == b[j] ? dp[i + 1][j + 1] + 1 : max(dp[i + 1][j], dp[i][j + 1])
            }
        }
        var i = 0, j = 0, unmatched: [Int] = []
        while i < a.count {
            if j < b.count, a[i] == b[j] { i += 1; j += 1 }
            else if j < b.count, dp[i][j + 1] >= dp[i + 1][j] { j += 1 }
            else { unmatched.append(i); i += 1 }
        }
        guard let first = unmatched.first, let last = unmatched.last, last - first + 1 == unmatched.count else { return [:] }
        let name = entry.slots[0][0], type = entry.slots[0][1]
        guard let value = resolver.resolve(type: type, name: name, said: words.original(first, last), norm: Array(a[first...last])) else { return [:] }
        return [name: value]
    }
}

/// TF-IDF over the catalog's examples: words and word pairs, light stemming, cosine closeness.
struct LexicalIndex: Sendable {
    let examples: [(id: String, words: [String])]
    private let vectors: [[String: Double]]
    private let idf: [String: Double]
    private let postings: [String: [Int]]

    init(_ examples: [(id: String, words: [String])]) {
        self.examples = examples
        let features = examples.map { Self.features($0.words) }
        var df: [String: Int] = [:]
        for f in features { for k in Set(f.keys) { df[k, default: 0] += 1 } }
        let n = Double(examples.count)
        let idf = df.mapValues { log((n + 1) / (Double($0) + 0.5)) }
        self.idf = idf
        vectors = features.map { Self.normalize($0, idf) }
        var postings: [String: [Int]] = [:]
        for (i, v) in vectors.enumerated() { for k in v.keys { postings[k, default: []].append(i) } }
        self.postings = postings
    }

    static let stop: Set<String> = ["the", "a", "an", "my", "me", "this", "to", "in", "on", "of", "for", "it", "i", "is", "and", "please", "you", "can", "could"]

    static func stem(_ w: String) -> String {
        var s = w
        if s.hasSuffix("'s") { s.removeLast(2) }
        if s.count > 4, s.hasSuffix("ies") { return String(s.dropLast(3)) + "y" }
        if s.count > 3, s.hasSuffix("s"), !s.hasSuffix("ss") { s.removeLast() }
        return s
    }

    static func features(_ words: [String]) -> [String: Double] {
        let stems = words.map(stem)
        var f: [String: Double] = [:]
        for s in stems { f[s, default: 0] += Self.stop.contains(s) ? 0.3 : 1 }
        for (x, y) in zip(stems, stems.dropFirst()) where !(stop.contains(x) && stop.contains(y)) { f[x + " " + y, default: 0] += 0.5 }
        return f
    }

    static func normalize(_ f: [String: Double], _ idf: [String: Double]) -> [String: Double] {
        var v: [String: Double] = [:]
        for (k, tf) in f { if let w = idf[k] { v[k] = tf * w } }
        let norm = sqrt(v.values.reduce(0) { $0 + $1 * $1 })
        return norm > 0 ? v.mapValues { $0 / norm } : v
    }

    /// Workflows by their closest example: (id, closeness, that example's number), best first.
    /// `blend`: another closeness per example (0 to 1), averaged in at `blendWeight`.
    func rank(_ words: [String], excluding: Int?, blend: [Double]? = nil, blendWeight: Double = 0.4) -> [(String, Double, Int)] {
        let q = Self.normalize(Self.features(words), idf)
        var scores: [Int: Double] = [:]
        for (k, w) in q { for i in postings[k] ?? [] where i != excluding { scores[i, default: 0] += w * (vectors[i][k] ?? 0) } }
        if let blend {
            for i in scores.keys { scores[i] = scores[i]! * (1 - blendWeight) }
            for (i, b) in blend.enumerated() where i != excluding && b > 0 { scores[i, default: 0] += b * blendWeight }
        }
        var best: [String: (Double, Int)] = [:]
        for (i, s) in scores where s > (best[examples[i].id]?.0 ?? 0) { best[examples[i].id] = (s, i) }
        return best.map { ($0.key, $0.value.0, $0.value.1) }.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }
    }
}

/// Apple's on-device sentence embeddings (NaturalLanguage) of the catalog's examples, built once.
final class SemanticIndex: @unchecked Sendable {
    private let model: NLEmbedding
    private let vectors: [[Double]]

    init?(_ texts: [String]) {
        guard let model = NLEmbedding.sentenceEmbedding(for: .english) else { return nil }
        self.model = model
        vectors = texts.map { Self.unit(model.vector(for: $0) ?? []) }
    }

    static func unit(_ v: [Double]) -> [Double] {
        let n = sqrt(v.reduce(0) { $0 + $1 * $1 })
        return n > 0 ? v.map { $0 / n } : v
    }

    /// Closeness of the text to each example, 0 to 1, in example order.
    func scores(_ text: String) -> [Double]? {
        guard let q = model.vector(for: text).map(Self.unit), !q.isEmpty else { return nil }
        return vectors.map { v in v.count == q.count ? max(0, zip(v, q).reduce(0) { $0 + $1.0 * $1.1 }) : 0 }
    }
}
