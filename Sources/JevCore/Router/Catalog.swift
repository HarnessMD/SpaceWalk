import Foundation

/// The workflow catalog the router chooses from: ids, spoken examples, slots, and where each one can run.
/// Read once from `CatalogData`, which `scripts/router-catalog.py` writes from the research catalog.
public struct WorkflowCatalog: Sendable {
    public struct Entry: Sendable, Decodable {
        public var id: String
        /// The app as the catalog names it ("Chrome / Safari", "Focused editor", "Notes").
        public var app: String
        /// Where it acts: `any`, `browser`, `editor` (a focused text field), `bundle:<id>` or `host:<name>`.
        public var scope: String
        /// It acts on what is in front, so it only fits when the scope holds. Otherwise the scope only ranks it higher.
        public var strict: Bool
        /// `none`, `pick-one` or `free-text`: what a model must still do once the id and slots are known.
        public var needs: String
        /// The catalog's estimated top-40 rank, 0 when not ranked.
        public var rank: Int
        public var freq: String
        public var slots: [[String]]
        public var say: [String]

        public var slotNames: [String] { slots.map { $0[0] } }
        public func slotType(_ name: String) -> String? { slots.first { $0[0] == name }?[1] }
    }

    public let entries: [Entry]
    private let index: [String: Int]

    public init(_ entries: [Entry]) {
        self.entries = entries
        index = Dictionary(entries.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { a, _ in a })
    }

    public subscript(id: String) -> Entry? { index[id].map { entries[$0] } }

    /// The bundled catalog, decoded on first use (a few ms).
    public static let shared: WorkflowCatalog = {
        let entries = (try? JSONDecoder().decode([Entry].self, from: Data(CatalogData.json.utf8))) ?? []
        let writing = (try? JSONDecoder().decode([Entry].self, from: Data(WritingCatalog.json.utf8))) ?? []
        // Keep the original slot schema for IDs already served by the shipped picker.
        let existing = Set(entries.map(\.id))
        return WorkflowCatalog(entries + writing.filter { !existing.contains($0.id) })
    }()
}

/// What the router may know about the screen: the app, the tab's host and whether a text field has the focus.
/// Never the screen's text.
public struct ScreenContext: Sendable, Equatable {
    public var bundleId: String
    public var appName: String
    public var host: String?
    public var editableFocus: Bool

    public init(bundleId: String, appName: String = "", host: String? = nil, editableFocus: Bool = false) {
        self.bundleId = bundleId; self.appName = appName; self.host = host; self.editableFocus = editableFocus
    }

    public init(_ o: Observation) {
        self.init(bundleId: o.app.bundleId, appName: o.app.name, host: o.pageHost,
                  editableFocus: o.focusedField.map { !$0.secure } ?? false)
    }

    /// Whether a workflow with this scope acts on what is in front now.
    public func satisfies(_ scope: String) -> Bool {
        if scope == "any" { return true }
        if scope == "browser" { return Config.browserBundleIds.contains(bundleId) }
        if scope == "editor" { return editableFocus }
        if scope.hasPrefix("bundle:") { return bundleId.caseInsensitiveCompare(scope.dropFirst(7)) == .orderedSame }
        if scope.hasPrefix("host:") {
            guard Config.browserBundleIds.contains(bundleId), var h = host?.lowercased() else { return false }
            if h.hasPrefix("www.") { h.removeFirst(4) }
            let want = String(scope.dropFirst(5))
            return h == want || h.hasSuffix("." + want)
        }
        return false
    }
}

/// The user's words as tokens: a normalized form to match on, and where each token stands in the original,
/// so a slot is cut from the words as they were said.
struct RouterWords {
    let text: String
    let norm: [String]
    let ranges: [Range<String.Index>]

    init(_ raw: String) {
        text = raw
        var norm: [String] = [], ranges: [Range<String.Index>] = []
        var i = raw.startIndex
        while i < raw.endIndex {
            while i < raw.endIndex, raw[i].isWhitespace { i = raw.index(after: i) }
            guard i < raw.endIndex else { break }
            var j = i
            while j < raw.endIndex, !raw[j].isWhitespace { j = raw.index(after: j) }
            let token = Self.normalize(String(raw[i..<j]))
            if !token.isEmpty { norm.append(token); ranges.append(i..<j) }
            i = j
        }
        self.norm = norm; self.ranges = ranges
    }

    static func normalize(_ token: String) -> String {
        Transcript.normalizeToken(token.replacingOccurrences(of: "\u{2019}", with: "'").replacingOccurrences(of: "-", with: ""))
    }

    /// The original words from token `a` through token `b`, without the sentence's end punctuation.
    func original(_ a: Int, _ b: Int) -> String {
        String(text[ranges[a].lowerBound..<ranges[b].upperBound]).trimmingCharacters(in: CharacterSet(charactersIn: " .,?!;:"))
    }
}
