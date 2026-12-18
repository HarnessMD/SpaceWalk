import Foundation

/// One line of recognised text, in accessibility coordinates.
public struct TextLine: Codable, Sendable, Equatable {
    public var text: String
    public var confidence: Double
    public var frame: Frame
    public init(text: String, confidence: Double, frame: Frame) { self.text = text; self.confidence = confidence; self.frame = frame }
}

/// Joins controls, the text accessibility reports, and recognised text into one list in reading
/// order. Accessibility wins: recognised text only fills in what accessibility leaves out.
public enum ElementMerge {
    public struct Merged: Sendable, Equatable {
        public var elements: [Element] = []
        /// Controls and lines that turned out to be on the deny list ("Send") once their text was read.
        public var withheld: [Element] = []
    }

    public static let minConfidence = 0.3
    /// A control covering more of the window than this is a background, not a label's owner.
    static let backgroundShare = 0.4

    /// Whether a recognised line shares its row with `shield` and reaches into it. A line above or below
    /// may touch the edge, since recognised frames are a little loose.
    static func runsInto(_ shield: Frame, _ line: Frame) -> Bool {
        let across = min(shield.x + shield.width, line.x + line.width) - max(shield.x, line.x)
        let down = min(shield.y + shield.height, line.y + line.height) - max(shield.y, line.y)
        return across > 3 && down > 0.3 * min(line.height, shield.height)
    }

    /// Lines of recognised text in one list, not counting the ones that name a control.
    static let maxRecognised = 20

    private static let longNumber = try! NSRegularExpression(pattern: #"(?<![\p{L}\p{N}])(?:\d{6,}|\d(?:[ .\-]?\d){8,})(?![\p{L}\p{N}])"#)
    private static let keyLike = try! NSRegularExpression(pattern: #"\b(?:sk|pk|rk|ghp|gho|ghs|github_pat|xox[a-z]|AKIA|AIza)[_\-]?[\w\-]{12,}|\b\p{Hex_Digit}{8}(?:-\p{Hex_Digit}{4}){3}-\p{Hex_Digit}{12}\b|[\w\-+/=]*(?=[\w+=]*\d)(?=[\w+=]*[A-Za-z])[\w+=]{20,}[\w\-+/=]*"#)

    /// Text for a decider, which may be a hosted one: card, account and phone numbers, long codes and keys are taken
    /// out. Email addresses already are when the text is read (`AXWalker.clean`).
    public static func masked(_ text: String) -> String {
        func without(_ pattern: NSRegularExpression, _ t: String, _ word: String) -> String {
            pattern.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: word)
        }
        return without(longNumber, without(keyLike, text, "key"), "number")
    }

    /// The list with one of each kind of nameless control in each part of the window, as `AXWalker` makes it.
    public static func withoutLookalikes(_ list: [Element]) -> [Element] {
        var seen = Set<String>()
        return list.filter { !$0.text.isEmpty || $0.editable || seen.insert("\($0.role)|\($0.where)").inserted }
    }

    /// - Parameter shields: where the user's own content and the withheld controls are. Text there is left out.
    public static func merge(_ controls: [Element], shields: [Frame], texts: [TextLine] = [], lines: [TextLine], window: Frame, maxElements: Int = Config.maxElements) -> Merged {
        var out = controls
        var added: [Element] = []
        var labels: [Int: String] = [:]      // whole labels read for unlabelled controls, before they are cut to length
        var denied: [Element] = [], recognised = 0
        let shields = shields + controls.filter { $0.editable || $0.secure }.map(\.frame)
        let background = window.width * window.height * backgroundShare
        for (line, seen) in texts.map({ ($0, false) }) + lines.map({ ($0, true) }) {
            let text = masked(line.text.trimmingCharacters(in: .whitespacesAndNewlines))
            guard line.confidence >= minConfidence, text.contains(where: { $0.isLetter || $0.isNumber }) else { continue }
            let (x, y) = line.frame.center
            func holds(_ f: Frame) -> Bool { x >= f.x && x <= f.x + f.width && y >= f.y && y <= f.y + f.height }
            // Accessibility reports a text apart from the field beside it. Recognition may read both as one line.
            guard holds(window), !shields.contains(where: { holds($0) || (seen && runsInto($0, line.frame)) }) else { continue }
            // Recognised text that accessibility already reported, word for word.
            if seen, added.contains(where: { $0.fromPixels == nil && holds($0.frame) }) { continue }
            let owner = out.indices
                .filter { holds(out[$0].frame) && out[$0].frame.width * out[$0].frame.height < background }
                .min { out[$0].frame.width * out[$0].frame.height < out[$1].frame.width * out[$1].frame.height }
            if let owner {
                guard out[owner].text.isEmpty || out[owner].fromPixels == true else { continue }
                let label = [labels[owner] ?? out[owner].text, text].filter { !$0.isEmpty }.joined(separator: " ")
                labels[owner] = label
                out[owner].text = String(label.prefix(Config.maxElementTextChars))
                if seen { out[owner].fromPixels = true }
            } else {
                let e = Element(id: "", role: "text", text: String(text.prefix(Config.maxElementTextChars)), where: ScreenGrid.word(line.frame, in: window),
                                editable: false, secure: false, frame: line.frame, fromPixels: seen ? true : nil)
                // Read from pixels it may be a button nobody reported. Text accessibility reports is only text.
                if seen, text.count > Config.maxElementTextChars, Config.isDenied(text: text) { denied.append(e) }
                else if !seen { added.append(e) }
                else if recognised < maxRecognised { recognised += 1; added.append(e) }
            }
        }
        let named = Set(labels.filter { $0.value.count > Config.maxElementTextChars && Config.isDenied(text: $0.value) }.keys)
        denied = named.sorted().map { out[$0] } + denied
        out = out.indices.filter { !named.contains($0) }.map { out[$0] }
        // Controls first when the cap bites, then reading order: 24 pt bands, left to right.
        let kept = out.prefix(maxElements) + added.prefix(max(0, maxElements - out.count))
        return Merged(elements: inReadingOrder(Array(kept)), withheld: denied)
    }

    static func inReadingOrder(_ list: [Element]) -> [Element] {
        list.sorted { a, b in
            let ra = Int(a.frame.y / 24), rb = Int(b.frame.y / 24)
            return ra != rb ? ra < rb : a.frame.x < b.frame.x
        }
    }
}

extension Observation {
    /// The screen as accessibility alone names its controls: no recognised text, and no plain text. It tells whether
    /// the screen has changed, since recognised text arrives late.
    func withoutScreenText() -> Observation {
        func plain(_ list: [Element]) -> [Element] {
            ElementMerge.withoutLookalikes(list.compactMap { e in
                guard e.role != "text" else { return nil }
                var e = e
                if e.fromPixels == true { e.text = ""; e.fromPixels = nil }
                if e.text.isEmpty { e.hasTwin = nil }
                return e
            })
        }
        var o = self
        // Withheld only because of what was read: to accessibility they are controls without a name.
        let read = withheld.filter { $0.fromPixels == true && $0.role != "text" }
        o.elements = plain(read.isEmpty ? elements : ElementMerge.inReadingOrder(elements + read))
        o.withheld = withheld.filter { $0.fromPixels != true && $0.role != "text" }
        return o
    }
}

public enum ScreenGrid {
    /// 3x3 grid word for a frame's centre inside `container`.
    public static func word(_ f: Frame, in container: Frame) -> String {
        let (cx, cy) = f.center
        let col = container.width > 0 ? min(2, max(0, Int((cx - container.x) / container.width * 3))) : 1
        let row = container.height > 0 ? min(2, max(0, Int((cy - container.y) / container.height * 3))) : 1
        let rows = ["top", "middle", "bottom"], cols = ["left", "center", "right"]
        if row == 1 && col == 1 { return "center" }
        return "\(rows[row])-\(cols[col])"
    }
}

/// Keeps an element's id the same from one snapshot of a window to the next, so a decision made on
/// one snapshot can be checked against a newer one.
///
/// An id is kept only when there is one possible match each way. Anything less certain gets a new id:
/// a step prepared on the old one is then dropped and decided again, which is safe, while a click on
/// the wrong row is not.
public struct ElementTracker: Sendable {
    /// How far an element may move, and how much its size may change, and still count as the same one
    /// (the plan's discard rule).
    public static let maxMove = 12.0
    public static let maxResize = 0.2
    private var window = ""
    private var last: [Element] = []
    private var next = 1

    public init() {}

    /// - Parameter window: names the window. A different one starts with no known elements; ids go on counting.
    public mutating func assignIds(_ elements: [Element], window: String) -> [Element] {
        if window != self.window { self.window = window; last = [] }
        let old = last
        var out = elements
        // Nothing changed at all: the same screen, read again.
        let unchanged = old.count == out.count && zip(old, out).allSatisfy { Self.sameKind($0, $1) && $0.frame == $1.frame }
        let matches = out.map { e in old.indices.filter { Self.couldBe(old[$0], e) } }
        var claims = [Int](repeating: 0, count: old.count)
        for m in matches { for i in m { claims[i] += 1 } }
        for i in out.indices {
            var kept: String?
            if unchanged { kept = old[i].id }
            else if matches[i].count == 1, let o = matches[i].first, claims[o] == 1, Self.sameRow(o, in: old, i, in: out) { kept = old[o].id }
            if let kept { out[i].id = kept } else { out[i].id = String(format: "e%02d", next); next += 1 }
        }
        last = out
        return out
    }

    /// Finds an element again in a newer list, by what it is and where, never by its id: without a tracker, ids
    /// are numbered anew on every look. Nil when it is gone, or when anything else could be it.
    /// - Parameter texts: the plain text of both looks, to tell rows apart by.
    public static func find(_ target: Element, from old: [Element], in new: [Element], texts: (old: [TextLine], new: [TextLine]) = ([], [])) -> Element? {
        let o = old.firstIndex { $0.id == target.id } ?? old.count
        let old = o < old.count ? old : old + [target]
        // Nothing changed at all, so two of a kind are still told apart by their place. A list can show other rows in
        // the same cells, and then only the text beside them differs.
        if old.count == new.count, !repeated(o, in: old) || rowTexts(old[o], texts.old) == rowTexts(new[o], texts.new),
           zip(old, new).allSatisfy({ sameKind($0, $1) && $0.frame == $1.frame }) { return new[o] }
        let matches = new.indices.filter { couldBe(old[o], new[$0]) }
        guard matches.count == 1, let n = matches.first, old.indices.filter({ couldBe(old[$0], new[n]) }).count == 1, sameRow(o, in: old, n, in: new, texts: texts) else { return nil }
        return new[n]
    }

    private static func sameKind(_ a: Element, _ b: Element) -> Bool {
        a.role == b.role && a.text == b.text && a.secure == b.secure && a.editable == b.editable && a.container == b.container
    }

    private static func couldBe(_ a: Element, _ b: Element) -> Bool {
        func close(_ x: Double, _ y: Double) -> Bool { abs(x - y) <= maxResize * max(x, y) }
        return sameKind(a, b) && close(a.frame.width, b.frame.width) && close(a.frame.height, b.frame.height)
            && hypot(a.frame.center.x - b.frame.center.x, a.frame.center.y - b.frame.center.y) <= maxMove
    }

    /// A list scrolled by exactly one row puts each "Delete" where the one before it was. So a label
    /// that is on screen more than once must also have the same things beside it.
    private static func sameRow(_ a: Int, in old: [Element], _ b: Int, in new: [Element], texts: (old: [TextLine], new: [TextLine]) = ([], [])) -> Bool {
        guard repeated(a, in: old) || repeated(b, in: new) else { return true }
        // Recognised text can arrive between the two looks, so it says nothing about the row.
        func row(_ i: Int, _ list: [Element]) -> [String] { beside(i, in: list).map { "\(list[$0].role)|\(list[$0].fromPixels == true ? "" : list[$0].text)" }.sorted() }
        let was = row(a, old), said = rowTexts(old[a], texts.old)
        return !(was.isEmpty && said.isEmpty) && was == row(b, new) && said == rowTexts(new[b], texts.new)
    }

    /// The plain text on an element's row, its own included.
    private static func rowTexts(_ e: Element, _ texts: [TextLine]) -> [String] {
        texts.filter { onRow(of: e, $0.frame) }.map(\.text).sorted()
    }

    private static func onRow(of e: Element, _ frame: Frame) -> Bool {
        abs(frame.center.y - e.frame.center.y) <= max(10, e.frame.height / 2)
    }

    /// Whether another row could look just like the element's own: its label is on screen more than once, and so
    /// is everything beside it, plain text included. Text read from pixels does not count: it may be wrong or late.
    static func couldBeAnotherRow(_ target: Element, in list: [Element], texts: [TextLine] = []) -> Bool {
        guard let i = list.firstIndex(where: { $0.id == target.id }) else { return true }
        return repeated(i, in: list) && beside(i, in: list).allSatisfy { list[$0].fromPixels == true || repeated($0, in: list) }
            && rowTexts(target, texts).allSatisfy { t in texts.filter { $0.text == t }.count > 1 }
    }

    private static func repeated(_ i: Int, in list: [Element]) -> Bool {
        list[i].hasTwin == true || list.indices.contains { $0 != i && list[$0].role == list[i].role && list[$0].text == list[i].text }
    }

    private static func beside(_ i: Int, in list: [Element]) -> [Int] {
        list.indices.filter { $0 != i && onRow(of: list[i], list[$0].frame) && !(list[$0].role == "text" && list[$0].fromPixels == true) }
    }
}
