import Foundation

/// A read-only view of already available local context. Never include these lines in hosted requests.
public enum ModelScreen {
    public static func line(app: String?, title: String?, focus: String?) -> String? {
        func clean(_ value: String?) -> String {
            let s = (value ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return s.isEmpty ? "?" : s
        }
        let parts = [clean(app), String(clean(title).prefix(80)), focus == "text" ? "typing" : focus == "other" ? "not typing" : "?"]
        return parts.allSatisfy { $0 == "?" } ? nil : parts.joined(separator: " | ")
    }

    public static func line(_ snap: LiveSnapshot?) -> String? {
        guard let snap, snap.screenContext() != nil, let front = snap.front else { return nil }
        return line(app: front.app.name, title: front.windowTitle,
                    focus: front.focusedRole.map { _ in front.editableFocus ? "text" : "other" })
    }

    public static func visible(_ snap: LiveSnapshot?) -> Observation? {
        guard let snap, let context = snap.screenContext(), let tree = snap.tree,
              context.bundleId == tree.app.bundleId, let front = snap.front, tree.app.isSame(as: front.app),
              (snap.ageMs(.tree) ?? .infinity) <= 1500, !tree.localOnly, !tree.unavailable else { return nil }
        return tree
    }

    public static func label(_ element: Element) -> String {
        "\(element.role): \(element.text)".split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    public static func prompt(_ request: String, snapshot: LiveSnapshot?) -> [String] {
        let header = line(snapshot).map { ["Screen: " + $0] } ?? []
        guard let tree = visible(snapshot) else { return header }
        let words = Set(Transcript.tokens(request))
        let lines = tree.elements.filter { !$0.secure && !$0.text.isEmpty }.map(label)
        let scores = lines.map { words.intersection(Transcript.tokens($0)).count }
        let indices = lines.indices.sorted { scores[$0] == scores[$1] ? $0 < $1 : scores[$0] > scores[$1] }
        return header + indices.prefix(6).sorted().map { "- " + String(lines[$0].prefix(40)) }
    }
}
