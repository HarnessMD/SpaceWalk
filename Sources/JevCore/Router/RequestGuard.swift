import Foundation

/// Inspect the whole transcript before splitting it or dispatching even an exact shortcut.
enum RequestGuard {
    enum Action: Equatable { case proceed, hard, cancel, replace(String) }

    // Only a slot introducer grants a literal reading. A completed action followed by
    // "only if", or a recipient without message content, still needs the condition checked.
    private static func startsLiteral(_ prefix: String, suffix: String) -> Bool {
        func ends(_ pattern: String) -> Bool {
            prefix.range(of: #"\b(?:"# + pattern + #")$"#, options: .regularExpression) != nil
        }
        let name = "(?:name|title|phrase|words?|exact text|the text)"
        if ends("named|called|titled|saying|that (?:says|reads)|reading|(?:the |with |of )?\(name)(?: is| as)?") { return true }
        if ends("search(?:ing)?|google|look up|look for|find|locate|spotlight|play|type|dictate") { return true }
        if ends("(?:search|google|look|find|scan|check|matches|results) (?:[a-z0-9]+ ){0,5}(?:for|of|matching)")
            || ends("(?:find|search) (?:this(?: one)?|me|(?:in|from) .+)|matching") { return true }
        if ends("(?:replace|change|swap|substitute)(?: .+)? (?:with|to|by|into|for)|(?:enter|write|type) (?:out|exactly|the text)") { return true }
        if prefix.contains("draft"), ends("text|write|put|like") { return true }
        let noun = "(?:file|note|album|song|track|(?:google )?doc(?:ument)?|(?:reminders )?list)"
        if ends("(?:open|launch|show|pull up|bring up|switch to|go to|name|call|new) (?:my |the |a )?(?:new |photos )?\(noun)")
            || ends("\(noun) (?:open|kholo|named|called|titled)(?: please)?") { return true }
        if ends("(?:mein|par|pe|ko)"),
           suffix.range(of: #"\b(?:search|khojo|dhund\w*|dhundo|badlo|naam)\b"#, options: .regularExpression) != nil { return true }
        return ends("open|open up|bring up|pull up|put|use|substitute|open my|jump to my") &&
            suffix.range(of: #"\b(?:(?:in|into|as|for) (?:google docs|notes|spotlight|the selection|a new note title)|file|document|tab|album|doc)$"#, options: .regularExpression) != nil
    }

    /// A second repair can withdraw the correction itself. Each replacement must shrink.
    static func resolved(_ text: String) -> String? {
        var request = text
        while true {
            switch inspect(request) {
            case .cancel: return nil
            case .replace(let next):
                guard next.count < request.count else { return nil }
                request = next
            case .hard, .proceed: return request
            }
        }
    }

    static func inspect(_ text: String) -> Action {
        let trim = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        // Do not let a false start become a short, valid command via the picker.
        if text.range(of: #"(?i)\b(?:chhodo|i changed my mind|i take (?:it|that) back|don['’]?t bother|better not|let['’]?s not|oh leave it|hold it don['’]?t)\b"#, options: .regularExpression) != nil { return .cancel }
        let withdrawn = #"(?i)\b(?:nah|hang on|(?:cancel|scratch|ignore|disregard|forget) (?:my |the )?(?:last |whole )?(?:request|thing|words?)|forget i said|leave it|i changed mind|i don['’]?t want)\b"#
        if text.range(of: withdrawn, options: .regularExpression) != nil { return .cancel }
        let markers = #"(?i)\b(?:never\s*mind|never mine|scratch that|no[, ]+wait|cancel that|forget (?:it|that)|i (?:mean|meant)|on second thought|change that to|make that|actually|sorry|correction|hold on|wait|no|nahi|instead(?=\s+\w))\b"#
        guard let match = text.range(of: markers, options: .regularExpression) else {
            let incomplete = #"(?i)\b(?:if|unless|when|until|till)(?: (?:i|we|he|she|they|the|a|an|my|your))?[.,!? ]*$"#
            if text.range(of: incomplete, options: .regularExpression) != nil, conditional(text) == .hard { return .cancel }
            let unfinished = #"(?i)^(?:play|search|google|put|make|set)\b.+\b(?:that (?:goes|says)|(?:what|why|how|where) (?:is|does|do) (?:my|the|your)|by how|(?:my|the|a|your) (?:this|that|these|those))[ .?!]*$"#
            return text.range(of: unfinished, options: .regularExpression) == nil ? conditional(text) : .cancel
        }
        let marker = text[match].lowercased()
        let before = String(text[..<match.lowerBound]).trimmingCharacters(in: trim)
        let prefix = StepCandidates.tokens(before).joined(separator: " ")
        let tail = String(text[match.upperBound...]).trimmingCharacters(in: trim)
            .replacingOccurrences(of: #"(?i)[, ]+instead$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)^(?:(?:please|just|only|no|sorry|hold on|cancel that)[, ]+)+"#, with: "", options: .regularExpression)
        // The first word of a title or dictated payload is not a repair.
        if prefix.range(of: #"^(?:please )?(?:play|search for|google|look up|type)$|\b(?:called|titled|named|saying|that says)$"#, options: .regularExpression) != nil
            || prefix.range(of: #"^(?:please )?(?:dictate|take dictation)\b"#, options: .regularExpression) != nil {
            return conditional(text)
        }
        if prefix.isEmpty && marker.range(of: #"^no[, ]+wait$"#, options: .regularExpression) == nil {
            if marker == "no", text.lowercased().hasPrefix("no,") { return .cancel }
            return conditional(text)
        }
        if ["no", "wait", "nahi"].contains(marker) {
            if prefix.range(of: #"\b(?:with|having|say|if|when|unless)$"#, options: .regularExpression) != nil
                || ["on", "to"].contains(prefix) || prefix.hasSuffix(" to") && marker == "wait"
                || prefix.range(of: #"\b(?:saying|that says|that reads|named|called|titled)\b"#, options: .regularExpression) != nil {
                return conditional(text)
            }
            if marker == "nahi", tail.range(of: #"\btoh\b"#, options: .regularExpression) != nil { return .hard }
        }
        // "If there is no sound" is a prerequisite, not a change of mind.
        let prerequisite = conditional(before) == .hard
        if ["no", "wait", "sorry"].contains(marker), prerequisite,
           tail.range(of: #"(?i)\b(?:don['’]?t|never mind|cancel|forget|instead|keep|leave)\b"#, options: .regularExpression) == nil {
            return .hard
        }
        let words = StepCandidates.tokens(tail)
        if words.isEmpty || tail.range(of: #"(?i)^(?:don['’]?t|do not|leave|keep|forget|never|stop it|cancel|ignore|disregard|skip|let (?:it|this|that)|let[’']s skip|nothing|not|i|we|let['’]?s not|no|need|wrong|that['’]?s)\b"#, options: .regularExpression) != nil {
            return .cancel
        }
        // Never remove a prerequisite or turn words inside a dictated message into a command.
        if tail.range(of: #"(?i)\b(?:don['’]?t|do not|forget it|never mind|leave it|no change|not now|mat|chhodo)\b"#, options: .regularExpression) != nil { return .cancel }
        if prerequisite { return .cancel }
        if words.count == 1 && ["change", "instead", "later"].contains(words[0]) { return .cancel }
        let action = SpokenCommand.startsCommand(words) || tail.range(of: #"(?i)^(?:go|show|find|write|draft|text|check|take|make|turn|set|new|lock|hide|bring|look|get|reopen|restore|run|change|replace|start|full screen|reveal|screenshot|what|let[’']s)\b"#, options: .regularExpression) != nil
        // Speech can also put the verb after the target ("Safari open", "Firefox kholo").
        let reversed = words.indices.dropFirst().contains { i in
            SpokenCommand.startsCommand(Array(words[i...].prefix(2))) || ["show", "find", "lock", "hide", "kholo", "karo", "batao", "screenshot"].contains(words[i])
        }
        if action || reversed {
            if prefix.range(of: #"\b(?:type|text|tell|message|saying|search|google|play|email|write)\b"#, options: .regularExpression) != nil,
               tail.range(of: #"(?i)\b(?:send|delete|close|quit|remove|submit|post|email|message|text|tell)\b"#, options: .regularExpression) != nil { return .cancel }
            return .replace(tail)
        }
        // Inherit only an unambiguous, non-destructive verb, never a send/delete/close.
        if let verb = before.range(of: #"(?i)^(?:open|launch|switch to|go to|play|google|search for)\s+"#, options: .regularExpression),
           words.count <= 3, ["no", "sorry", "actually", "i mean", "i meant", "make that", "no wait"].contains(marker) {
            return .replace(String(before[verb]) + tail)
        }
        return .cancel
    }

    private static func conditional(_ text: String) -> Action {
        // Conditions of several words. Nothing here waits for an event, so the planner has to look first.
        let lowered = text.lowercased()
            .replacingOccurrences(of: #"\b(?:as soon as|in case|(?:as|so) long as|depending on|the moment)\b"#, with: "if", options: .regularExpression)
        let words = lowered.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        // Preconditions can also be expressed as thresholds, event triggers or a question.
        let imperative = "(?:turn|open|start|stop|send|close|delete|switch|select|save|sleep|leave|publish|write|mute|unmute|show|launch|play|run)"
        // Inverted conditions ("should I ..."), questions, state + imperative, event triggers.
        let state = #"(?:low|empty|no|any|new|with|on|is|are|has|have|does)"#
        if lowered.range(of: #"^(?:should (?:i|we|it|the)|"# + state + #" .+ "# + imperative + #")\b"#, options: .regularExpression) != nil { return .hard }
        let prerequisite = #"\b(?:only (?:with|after|during)|in the event of|on (?:loss of|success|failure)|\w+te hi|agar|toh)\b"#
        let predicate = #"\b(?:(?:above|below|over|under) \w+|empty|not there) "# + imperative + #"\b"#
        if !lowered.hasPrefix("type "), !lowered.hasPrefix("dictate "),
           lowered.range(of: prerequisite + "|" + predicate, options: .regularExpression) != nil { return .hard }
        let markers: Set<String> = ["if", "unless", "when", "once", "whenever", "provided", "assuming", "until", "till"]
        for i in words.indices where markers.contains(words[i]) {
            let prefix = words[..<i].joined(separator: " ")
            if words[i] == "once", i == words.count - 1, i > 0 { continue }

            // A recipient alone is not a message. Search and title introducers open literal slots.
            let clause = prefix.components(separatedBy: " then ").last ?? prefix
            let boundary = clause.hasSuffix(" only") ? String(clause.dropLast(5)) : clause
            let suffix = words[i...].joined(separator: " ")
            let literalStart = startsLiteral(boundary, suffix: suffix)
            if clause.range(of: #"\band (?:then )?(?:send|delete|close|quit|submit|post|open|play|google|search)\b"#, options: .regularExpression) != nil,
               !literalStart { return .hard }
            if clause.range(of: #"(?:^|\band )(?:please )?(?:send|delete|close|quit|remove|submit|post)\b"#, options: .regularExpression) != nil,
               clause.range(of: #"\b(?:saying|that says|that reads)\b"#, options: .regularExpression) == nil { return .hard }
            if literalStart, !(clause.hasSuffix(" only") && boundary.hasSuffix("play")) { continue }
            if suffix.range(of: #"\b(?:mein|pe|wala|wale|wali)\b.*\b(?:search|khojo|dhund\w*|dhundo|kholo|jao|banao)\b"#, options: .regularExpression) != nil,
               clause.isEmpty || clause.hasSuffix(" mein") || clause.hasSuffix(" pe") { continue }
            if prefix.hasSuffix("only") || prefix.hasSuffix("even") { return .hard }
            let literal = #"\b(?:search(?: (?:google|youtube|the web))?+(?: for)?+|google|look up|play|click the|type|dictate|called|titled|named|saying|that says|subject|(?:text|tell|message|email|slack|send a message to|send a text to) (?:to )?+(?:my )?+\w+) (.+)$"#
            if clause.range(of: #"\b(?:about|regarding)$"#,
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
