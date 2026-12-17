import Foundation
import JevCore

/// A bounded, text-only history. No element ids, field values, window titles or pixels.
struct RecentScreen {
    private var views: [(time: Double, lines: [String])] = []

    mutating func expire() {
        let cutoff = Mono.now() - 120
        views.removeAll { $0.time <= cutoff }
    }

    mutating func remember(_ view: Observation) {
        expire()
        var lines: [String] = []
        let labels = view.elements.lazy.filter { !$0.editable && !$0.secure }.map(\.text)
        for text in view.texts.lazy.map(\.text).prefix(24) + labels.prefix(24) {
            let line = ElementMerge.masked(String(text.prefix(120))).split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if !line.isEmpty, !lines.contains(line) { lines.append(line) }
        }
        guard !lines.isEmpty else { return }
        if views.last?.lines == lines { views.removeLast() }
        views.append((view.takenAt, lines))
        if views.count > 1024 { views.removeFirst() }
    }

    mutating func context(for words: String) -> [String] {
        expire()
        let tokens = words.lowercased().split { !$0.isLetter }
        guard tokens.contains(where: { ["that", "this", "those", "earlier", "previous", "just", "before"].contains($0) }) else { return [] }
        var result: [String] = []
        // Prefer details that are no longer in the current view.
        var seen = Set(views.last?.lines ?? [])
        for view in views.dropLast().reversed() {
            for line in view.lines where seen.insert(line).inserted {
                result.append(line)
                if result.count == 20 { return result }
            }
        }
        return result
    }
}
