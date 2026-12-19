import Foundation
import JevCore

/// Ordering only. Matching a label never authorizes an action.
struct PageHint {
    let tabs: Bool
    let target: String?

    init(_ request: String?, label: String? = PageRead.target) {
        if let label {
            let name = Self.words(label)
            tabs = false
            target = name.isEmpty ? nil : name.joined(separator: " ")
            return
        }
        let words = Self.words(request ?? "")
        tabs = words.contains("tab") || words.contains("tabs")
        let verbs = ["click", "press", "tap", "select", "choose", "find", "open", "pick", "show"]
        guard !tabs, let index = words.firstIndex(where: verbs.contains) else { target = nil; return }
        var rest = words.dropFirst(index + 1)
        while let first = rest.first, ["on", "the", "a"].contains(first) { rest = rest.dropFirst() }
        if let last = rest.last, ["button", "link", "field"].contains(last) { rest = rest.dropLast() }
        target = rest.isEmpty ? nil : rest.joined(separator: " ")
    }

    func matches(_ label: String) -> Bool {
        guard let target else { return false }
        return Self.words(label).joined(separator: " ") == target
    }

    private static func words(_ s: String) -> [String] {
        s.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }
}
