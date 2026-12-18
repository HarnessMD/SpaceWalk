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
        // Conditions of several words. Nothing here waits for an event, so the planner has to look first.
        let lowered = text.lowercased()
            .replacingOccurrences(of: #"\b(?:as soon as|in case|as long as|depending on|the moment)\b"#, with: "if", options: .regularExpression)
        let words = lowered.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        let markers: Set<String> = ["if", "unless", "when", "once", "whenever", "provided", "assuming"]
        for i in words.indices where markers.contains(words[i]) {
            let prefix = words[..<i].joined(separator: " ")
            if words[i] == "once", i == words.count - 1, i > 0 { continue }
            if prefix.hasSuffix("only") || prefix.hasSuffix("even") { return .hard }
            // A literal must already have started. A recipient or a search introducer alone is not content.
            let clause = prefix.components(separatedBy: " then ").last ?? prefix
            let literal = #"\b(?:search(?: (?:google|youtube|the web))?+(?: for)?+|google|look up|play|click the|type|dictate|called|titled|named|saying|that says|subject|(?:text|tell|message|email|slack|send a message to|send a text to) (?:to )?+(?:my )?+\w+) (.+)$"#
            // "google when is Easter", "type if you can": after these the next words are always content.
            if clause.range(of: #"(?:\bsearch(?: (?:google|youtube|the web))?(?: for)?|\bgoogle|\blook up|\btype|\bdictate|\bcalled|\btitled|\bnamed|\bsaying|\bthat says|\babout|\bregarding)$"#,
                            options: .regularExpression) != nil { continue }
            guard let match = try? NSRegularExpression(pattern: literal).firstMatch(in: clause, range: NSRange(clause.startIndex..., in: clause)),
                  let range = Range(match.range(at: 1), in: clause) else { return .hard }
            let content = String(clause[range])
            // "text mom and dad if", "message the design team if" and "text John Smith if" hold only names: no message has
            // started, so the words after are a condition. A message has a pronoun, a verb or an explicit "saying".
            if match.range(at: 0).length > 0, let verb = Range(match.range(at: 0), in: clause),
               clause[verb].range(of: #"^(?:text|tell|message|email|slack|send a)\b"#, options: .regularExpression) != nil,
               clause.range(of: #"\b(?:saying|that says|about|regarding)\b"#, options: .regularExpression) == nil {
                let spoken: Set<String> = ["i", "im", "ill", "we", "you", "he", "she", "they", "is", "are", "was", "will", "can", "could", "should",
                                           "please", "call", "come", "leave", "go", "stop", "wait", "run", "help", "reply", "yes", "no", "dont"]
                if Set(content.split(separator: " ").map(String.init)).isDisjoint(with: spoken) { return .hard }
            }
            if ["for", "the", "a", "saying", "that", "to", "on slack", "on whatsapp", "in messages"].contains(content)
                || content.range(of: #"\band (?:then )?(?:send|open|close|quit|text|tell|message|email|call|click|play|launch|delete|lock|turn|reply)\b"#, options: .regularExpression) != nil {
                return .hard
            }
        }
        return .proceed
    }
}
