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
    public static let minConfidence = 0.3
    /// A control covering more of the window than this is a background, not a label's owner.
    static let backgroundShare = 0.4

    /// - Parameter withheld: controls the walk left out on purpose; text on them is left out too.
    public static func merge(_ controls: [Element], withheld: [Element], texts: [TextLine] = [], lines: [TextLine], window: Frame, maxElements: Int = Config.maxElements) -> [Element] {
        var out = controls
        var added: [Element] = []
        let background = window.width * window.height * backgroundShare
        for (line, seen) in texts.map({ ($0, false) }) + lines.map({ ($0, true) }) {
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.confidence >= minConfidence, text.contains(where: { $0.isLetter || $0.isNumber }) else { continue }
            let (x, y) = line.frame.center
            func holds(_ f: Frame) -> Bool { x >= f.x && x <= f.x + f.width && y >= f.y && y <= f.y + f.height }
            guard holds(window), !withheld.contains(where: { holds($0.frame) }), !controls.contains(where: { $0.secure && holds($0.frame) }) else { continue }
            // Recognised text that accessibility already reported, word for word.
            if seen, added.contains(where: { $0.fromPixels == nil && holds($0.frame) }) { continue }
            let owner = out.indices
                .filter { holds(out[$0].frame) && out[$0].frame.width * out[$0].frame.height < background }
                .min { out[$0].frame.width * out[$0].frame.height < out[$1].frame.width * out[$1].frame.height }
            if let owner {
                // What is typed in a field is the user's content, not its label.
                guard !out[owner].editable, out[owner].text.isEmpty || out[owner].fromPixels == true else { continue }
                out[owner].text = String([out[owner].text, text].filter { !$0.isEmpty }.joined(separator: " ").prefix(Config.maxElementTextChars))
                if seen { out[owner].fromPixels = true }
            } else {
                added.append(Element(id: "", role: "text", text: String(text.prefix(Config.maxElementTextChars)), where: ScreenGrid.word(line.frame, in: window),
                                     editable: false, secure: false, frame: line.frame, fromPixels: seen ? true : nil))
            }
        }
        // Controls first when the cap bites, then reading order: 24 pt bands, left to right.
        let kept = out.prefix(maxElements) + added.prefix(max(0, maxElements - out.count))
        return kept.sorted { a, b in
            let ra = Int(a.frame.y / 24), rb = Int(b.frame.y / 24)
            return ra != rb ? ra < rb : a.frame.x < b.frame.x
        }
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
/// one snapshot can be checked against a newer one. An id is never given to a different element.
public struct ElementTracker: Sendable {
    /// How far an element may move and still count as the same one (the plan's discard rule).
    public static let maxMove = 12.0
    private var window = ""
    private var last: [Element] = []
    private var next = 1

    public init() {}

    /// - Parameter window: names the window. A different one starts with no known elements; ids go on counting.
    public mutating func assignIds(_ elements: [Element], window: String) -> [Element] {
        if window != self.window { self.window = window; last = [] }
        var free = last
        var out = elements
        for i in out.indices {
            let e = out[i]
            let match = free.indices
                .filter { free[$0].role == e.role && free[$0].text == e.text && free[$0].secure == e.secure }
                .map { (index: $0, move: hypot(free[$0].frame.center.x - e.frame.center.x, free[$0].frame.center.y - e.frame.center.y)) }
                .filter { $0.move <= Self.maxMove }
                .min { $0.move < $1.move }
            if let match { out[i].id = free.remove(at: match.index).id }
            else { out[i].id = String(format: "e%02d", next); next += 1 }
        }
        last = out
        return out
    }
}
