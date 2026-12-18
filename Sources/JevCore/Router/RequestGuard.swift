import Foundation

/// Inspect the whole transcript before splitting it or dispatching even an exact shortcut.
enum RequestGuard {
    enum Action: Equatable { case proceed, hard, cancel, replace(String) }

    static func inspect(_ text: String) -> Action {
        if let marker = text.range(of: #"\b(?:never\s*mind|scratch that|no[, ]+wait|cancel that)\b"#,
                                   options: [.regularExpression, .caseInsensitive, .backwards]) {
            // "play nevermind" and "type cancel that order" are a title and dictation, not a withdrawal.
            let before = text[..<marker.lowerBound].lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
            let trim = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
            let tail = String(text[marker.upperBound...]).trimmingCharacters(in: trim)
                .replacingOccurrences(of: #"(?i)[, ]+instead$"#, with: "", options: .regularExpression)
            guard tail.range(of: #"(?i)^(?:please )?(?:open|launch|switch|go|close|quit|search|play|type|click|send|text|tell|message|email|show|find|write|draft)\s+\S"#,
                             options: .regularExpression) != nil else {
                let title = before.range(of: #"\b(?:play|search(?: for)?|google|look up|called|titled|named)$"#, options: .regularExpression) != nil
                let dictated = !tail.isEmpty && before.range(of: #"^(?:please )?(?:type|dictate)\b"#, options: .regularExpression) != nil
                return title || dictated ? .proceed : .cancel
            }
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
            // Dictation stays on this Mac, unless the words go on to a send or another action that the condition is for.
            if clause.range(of: #"^(?:please )?(?:type|dictate)\b"#, options: .regularExpression) != nil {
                let acts = #"\band (?:then )?(?:(?:send|submit|post|press|hit)(?: (?:it|this|that|enter|return|send))?$|(?:text|message|email|tell|call|delete|lock|turn|quit|close) (?!me\b|us\b))"#
                if clause.range(of: acts, options: .regularExpression) != nil { return .hard }
                continue
            }
            guard let match = try? NSRegularExpression(pattern: literal).firstMatch(in: clause, range: NSRange(clause.startIndex..., in: clause)),
                  let range = Range(match.range(at: 1), in: clause) else { return .hard }
            let content = String(clause[range])
            // "text mom and dad if", "message the design team if" and "text John Smith if" hold only names: no message has
            // started, so the words after are a condition. A message has a pronoun, a verb or an explicit "saying".
            if match.range(at: 0).length > 0, let verb = Range(match.range(at: 0), in: clause),
               clause[verb].range(of: #"^(?:text|tell|message|email|slack|send a)\b"#, options: .regularExpression) != nil,
               clause.range(of: #"\b(?:saying|that says|about|regarding)\b"#, options: .regularExpression) == nil {
                let said = content.split(separator: " ").map(String.init)
                let subjects: Set<String> = ["i", "im", "ill", "we", "you", "he", "she", "they", "it", "its", "is", "are", "was", "can", "could", "should", "please", "dont"]
                // "text Mia call back when free": a bare verb starts a message only right after a name, not in "text the help desk".
                let verbs: Set<String> = ["call", "come", "leave", "go", "stop", "wait", "run", "help", "reply", "yes", "no"]
                let group = clause[verb].range(of: #"^(?:text|tell|message|email|slack|send a (?:message|text) to) (?:to )?(?:the|our|a|my)\b"#, options: .regularExpression) != nil
                guard !Set(said).isDisjoint(with: subjects) || (!group && said.first.map(verbs.contains) == true) else { return .hard }
                // "text mom I'm late if my flight is delayed" states a fact that holds only under the condition. Not sending is the safe side.
                if content.range(of: #"\b(?:i m|i am|im|we re|we are)\b"#, options: .regularExpression) != nil,
                   content.range(of: #"\b(?:ll|will|can|could|should|would|might|call|let|ask|please|know|sure|unsure|wondering|checking|asking|seeing|ok|okay|good|fine|happy|glad|free)\b"#,
                                 options: .regularExpression) == nil { return .hard }
            }
            if ["for", "the", "a", "saying", "that", "to", "on slack", "on whatsapp", "in messages"].contains(content)
                || content.range(of: #"\band (?:then )?(?:send|open|close|quit|text|tell|message|email|call|click|play|launch|delete|lock|turn|reply)\b"#, options: .regularExpression) != nil {
                return .hard
            }
        }
        return .proceed
    }
}
