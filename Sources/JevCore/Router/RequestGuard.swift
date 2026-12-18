import Foundation

/// Inspect the whole transcript before splitting it or dispatching even an exact shortcut.
enum RequestGuard {
    enum Action: Equatable { case proceed, hard, cancel, replace(String) }

    static func inspect(_ text: String) -> Action {
        if let marker = text.range(of: #"\b(?:never\s*mind|scratch that|no[, ]+wait|cancel that)\b"#,
                                   options: [.regularExpression, .caseInsensitive, .backwards]) {
            let trim = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
            let tail = String(text[marker.upperBound...]).trimmingCharacters(in: trim)
                .replacingOccurrences(of: #"(?i)[, ]+instead$"#, with: "", options: .regularExpression)
            guard tail.range(of: #"(?i)^(?:please )?(?:open|launch|switch|go|close|quit|search|play|type|click|send|text|tell|message|email|show|find|write|draft)\s+\S"#,
                             options: .regularExpression) != nil else { return .cancel }
            return .replace(tail)
        }
        let words = text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        let markers: Set<String> = ["if", "unless", "when", "once", "whenever", "provided", "assuming"]
        for i in words.indices where markers.contains(words[i]) {
            let prefix = words[..<i].joined(separator: " ")
            if words[i] == "once", i == words.count - 1, i > 0 { continue }
            if prefix.hasSuffix("only") || prefix.hasSuffix("even") { return .hard }
            // A literal must already have started. A recipient or a search introducer alone is not content.
            let clause = prefix.components(separatedBy: " then ").last ?? prefix
            let literal = #"\b(?:search(?: (?:google|youtube|the web))?+(?: for)?+|google|look up|play|click the|type|dictate|called|titled|named|saying|that says|subject|(?:text|tell|message|email|slack|send a message to|send a text to) (?:to )?+(?:my )?+\w+) (.+)$"#
            guard let match = try? NSRegularExpression(pattern: literal).firstMatch(in: clause, range: NSRange(clause.startIndex..., in: clause)),
                  let range = Range(match.range(at: 1), in: clause) else { return .hard }
            let content = String(clause[range])
            if clause.range(of: #"\b(?:text|tell|message|email|slack) (?:my )?\w+ \w+$"#, options: .regularExpression) != nil,
               !["call", "come", "leave", "go", "stop", "wait", "run", "help", "reply", "yes", "no"].contains(content) {
                return .hard
            }
            if ["for", "the", "a", "saying", "that", "to", "on slack", "on whatsapp", "in messages"].contains(content)
                || content.range(of: #"\band (?:send|open|close|quit|text|tell|click|play|launch)\b"#, options: .regularExpression) != nil {
                return .hard
            }
        }
        return .proceed
    }
}
