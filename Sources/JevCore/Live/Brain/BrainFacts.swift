import Foundation

/// What the model is told of the screen: the app, the window, the focused field, the named controls, the text this Mac
/// read off the picture, and what changed. Built only from an observation that `ContextStore` has filtered.
enum BrainFacts {
    static let controls = 100, lines = 40

    /// Nil when nothing of this screen may leave the Mac: a private window, a password field or a blocked app.
    static func safe(_ raw: Observation, front: LiveFront?) -> Observation? {
        guard let front, !raw.unavailable, !raw.localOnly, front.app.isSame(as: raw.app),
              ContextStore.withheld(front) == nil, ContextStore.withheld(raw) == nil else { return nil }
        let o = ContextStore.filtered(raw, front: front)
        return o.blackedOut ? nil : o
    }

    static func screen(_ o: Observation, front: LiveFront, before: Observation? = nil) -> [String: JSONValue] {
        var out: [String: JSONValue] = ["app": .string(o.app.name)]
        if !front.openApps.isEmpty { out["open_apps"] = .array(front.openApps.prefix(40).map(JSONValue.string)) }
        if !front.tabs.isEmpty { out["tabs"] = .array(front.tabs.map { .string(clip($0, 100)) }) }
        if let selection = front.selection, !selection.isEmpty { out["selected_text"] = .string(selection) }
        if let title = front.windowTitle, !title.isEmpty { out["window"] = .string(clip(title, 100)) }
        if let host = o.pageHost { out["site"] = .string(host) }
        if let field = o.focusedField {
            out["focused_field"] = .string(clip(field.label ?? field.placeholder ?? field.role, 60))
        }
        out["controls"] = .array(names(o.elements.filter { $0.fromPixels != true }, limit: controls).map(JSONValue.string))
        let read = names(o.elements.filter { $0.fromPixels == true }, limit: lines)
        if !read.isEmpty { out["text_on_screen"] = .array(read.map(JSONValue.string)) }
        if o.truncated { out["more"] = "There is more than is listed. Scroll to see it." }
        if let before { out["changed"] = .string(change(from: before, to: o)) }
        return out
    }

    /// "button Save", one line for each name. Names that repeat say how often, for `which`.
    private static func names(_ elements: [Element], limit: Int) -> [String] {
        var order: [String] = [], count: [String: Int] = [:]
        for e in elements where !e.secure && !e.text.isEmpty {
            var line = e.isRecognisedText ? clip(e.text, 100) : (e.editable ? "field" : e.role) + " " + clip(e.text, 80)
            if e.checked == true { line += " (on)" }
            if count[line] == nil { order.append(line) }
            count[line, default: 0] += 1
        }
        return order.prefix(limit).map { count[$0]! > 1 ? $0 + " ×\(count[$0]!)" : $0 }
    }

    private static func change(from a: Observation, to b: Observation) -> String {
        if !a.app.isSame(as: b.app) { return "The front app is now \(b.app.name)." }
        if a.pageHost != b.pageHost, let host = b.pageHost { return "The page is now \(host)." }
        let was = Set(a.elements.map(\.text)), now = Set(b.elements.map(\.text))
        let new = b.elements.map(\.text).filter { !$0.isEmpty && !was.contains($0) }
        let gone = was.subtracting(now).filter { !$0.isEmpty }.count
        var parts: [String] = []
        if !new.isEmpty { parts.append("New: " + new.prefix(10).map { clip($0, 40) }.joined(separator: "; ") + ".") }
        if gone > 0 { parts.append("\(gone) gone.") }
        if a.focusedField != b.focusedField { parts.append("The caret or its field changed.") }
        if parts.isEmpty { return a.sameScreen(as: b) ? "Nothing." : "Something, with the same names." }
        return parts.joined(separator: " ")
    }

    static func clip(_ text: String, _ limit: Int) -> String {
        let line = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return line.count > limit ? line.prefix(limit - 1) + "…" : line
    }
}
