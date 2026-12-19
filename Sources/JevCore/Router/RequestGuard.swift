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
        if ends("(?:name|call) (?:my |a |the )?new (?:reminders )?(?:note|list|file|document|album)") { return true }
        let name = "(?:name|title|phrase|words?|exact text|the text)"
        if ends("named|called|titled|saying|that (?:says|reads)|reading|(?:the |with |of )?\(name)(?: is| as)?") { return true }
        if ends("search(?:ing)?|google|look up|look for|find|locate|spotlight|type|dictate") { return true }
        if ends("(?:search|google|look|find|scan|check|matches|results) (?:[a-z0-9]+ ){0,5}(?:for|of|matching)")
            || ends("(?:find|search) (?:this(?: one)?|me|(?:in|from) .+)|matching") { return true }
        if ends("(?:replace|change|swap|substitute)(?: .+)? (?:with|to|by|into|for)|(?:enter|write|type) (?:out|exactly|the text)") { return true }
        if prefix.contains("draft"), ends("text|write|put|like") { return true }
        if ends("(?:mein|par|pe|ko)"),
           suffix.range(of: #"\b(?:search|khojo|dhund\w*|dhundo|badlo|naam)\b"#, options: .regularExpression) != nil { return true }
        return ends("open|open up|bring up|pull up|put|use|substitute|open my|open the|show the|jump to my") &&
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

    private static let payload = #"(?i)\b(?:text|tell|message|email|reply|note|remind|type|write|add|dictate|slack(?=\s+\S)|saying|that says|that reads|send|draft)\b"#

    private static let strong = #"(?i)\b(?:no[, ]+wait|actually[, ]+no|scratch that|i mean|forget it|never\s*mind|cancel that)\b"#

    // Unknown prefixes may introduce dictated content. Only a bounded class
    // of commands without a message body can be repaired.
    private static func repairable(_ before: String) -> Bool {
        let words = StepCandidates.tokens(before)
        if words.isEmpty { return true }
        guard before.range(of: payload, options: .regularExpression) == nil else { return false }
        return before.range(of: #"(?i)^\s*(?:please )?(?:open|launch|switch to|go to|close|quit|delete|play|pause|mute|unmute|turn|set|lock|minimize|maximize)\b"#, options: .regularExpression) != nil
    }

    // A picker can select just the command inside a message even when inspect
    // preserves the whole transcript. Decline ambiguous input before any split,
    // early action or prediction. A genuine repair has already been resolved.
    static func ambiguousAction(_ text: String) -> Bool {
        let weak = #"(?i)\b(?:no|wait|sorry|actually|instead|hold on|make that|i meant)\b"#
        for pattern in [strong, weak] {
            guard let marker = text.range(of: pattern, options: .regularExpression) else { continue }
            let before = text[..<marker.lowerBound]
            let after = StepCandidates.tokens(String(text[marker.upperBound...]))
            if before.range(of: payload, options: .regularExpression) != nil || (pattern == strong && !repairable(String(before))) {
                if after.indices.contains(where: { startsAction(Array(after[$0...].prefix(2))) }) { return true }
            } else if pattern == weak, startsAction(after),
                      before.range(of: #"(?i)\b(?:close|quit|delete|remove|submit|post|ask|say|dm|put|let)\b"#, options: .regularExpression) != nil {
                return true
            }
        }
        return false
    }

    private static func startsAction(_ words: [String]) -> Bool {
        SpokenCommand.startsCommand(words) || ["go", "call", "show", "find", "write", "draft", "text", "check", "take",
            "make", "turn", "set", "new", "lock", "hide", "bring", "look", "get", "reopen", "restore",
            "run", "change", "replace", "start", "reveal", "screenshot"].contains(words.first ?? "")
    }

    static func inspect(_ text: String) -> Action {
        let trim = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        // Once dictation starts, even an apparent second command belongs to the
        // payload. Only a trailing withdrawal can discard the entire request.
        let withdrawal = #"(?i)\b(?:never\s*mind|scratch that|cancel that|forget it)(?:[, ]+(?:don['’]?t|do not) (?:send|post|submit)(?: it| that)?)?(?:[, ]+please)?[.!?, ]*$"#
        let marker = text.range(of: strong, options: .regularExpression)
        let before = marker.map { String(text[..<$0.lowerBound]) } ?? text
        if before.range(of: payload, options: .regularExpression) != nil || (marker != nil && !repairable(before)) {
            return text.range(of: withdrawal, options: .regularExpression) == nil ? conditional(text) : .cancel
        }
        if let marker {
            let prefix = StepCandidates.tokens(before).joined(separator: " ")
            if prefix.range(of: #"\b(?:play|search(?: for)?|google|look up|called|titled|named)$"#, options: .regularExpression) != nil {
                return conditional(text)
            }
            let tail = String(text[marker.upperBound...]).trimmingCharacters(in: trim)
                .replacingOccurrences(of: #"(?i)[, ]+instead$"#, with: "", options: .regularExpression)
            if tail.isEmpty || text.range(of: withdrawal, options: .regularExpression) != nil { return .cancel }
            // Never drop a prerequisite or inherit a destructive verb.
            if conditional(before) == .hard { return .hard }
            let words = StepCandidates.tokens(tail)
            if startsAction(words) {
                return .replace(tail)
            }
            if let verb = before.range(of: #"(?i)^(?:open|launch|switch to|go to|play|google|search for)\s+"#, options: .regularExpression),
               !words.isEmpty, words.count <= 3,
               tail.range(of: #"(?i)^(?:don['’]?t|do not|keep|leave|stop|no|not|cancel)\b"#, options: .regularExpression) == nil {
                return .replace(String(before[verb]) + tail)
            }
            return .cancel
        }
        // Negation may withdraw an action. It cannot introduce a replacement.
        if conditional(text) == .hard { return .hard }
        let withdrawn = #"(?i)\b(?:i changed my mind|i take (?:it|that) back|don['’]?t bother|better not|let['’]?s not|leave it|chhodo|(?:no|actually|wait|sorry)[, ]+(?:don['’]?t|do not|keep|forget|leave|do nothing|not now|no$))\b"#
        return text.range(of: withdrawn, options: .regularExpression) == nil ? .proceed : .cancel
    }

    static let conditionWords: Set<String> = ["if", "unless", "when", "once", "whenever", "provided", "assuming", "until", "till"]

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
        for i in words.indices where conditionWords.contains(words[i]) {
            let prefix = words[..<i].joined(separator: " ")
            if words[i] == "once", i == words.count - 1, i > 0 { continue }

            // A recipient alone is not a message. Search and title introducers open literal slots.
            let clause = prefix.components(separatedBy: " then ").last ?? prefix
            let boundary = clause.hasSuffix(" only") ? String(clause.dropLast(5)) : clause
            let suffix = words[i...].joined(separator: " ")
            // A condition can gate another step on either side of the slot.
            let second = #"\band (?:then )?(?:send|delete|close|quit|submit|post|press|hit|open|play|google|search|text|tell|message|email|lock|turn)\b"#
            if clause.range(of: second, options: .regularExpression) != nil ||
                suffix.range(of: second, options: .regularExpression) != nil { return .hard }

            // Only direct address distinguishes message content from a prerequisite
            // on delivery. A name or a statement alone is ambiguous.
            let message = #"\b(?:text|tell|message|email|slack|send)\b"#
            if clause.range(of: message, options: .regularExpression) != nil,
               clause.range(of: #"\b(?:draft|search|find|replace|type|dictate)\b"#, options: .regularExpression) == nil {
                let address = #"\b(?:text|tell|message|email|slack|send) .+ \b(?:call|ring|tell|let|ask|text|message|notify) me(?: know| back)?$"#
                if clause.range(of: address, options: .regularExpression) != nil,
                   suffix.range(of: #"^\w+ (?:you|your|free|ready|available)\b"#, options: .regularExpression) != nil { continue }
                return .hard
            }
            if clause.range(of: #"^(?:please )?(?:delete|close|quit|remove|submit|post)\b"#, options: .regularExpression) != nil { return .hard }
            if startsLiteral(boundary, suffix: suffix) { continue }
            if clause.range(of: #"^(?:please )?(?:type|dictate)\b"#, options: .regularExpression) != nil { continue }
            // A question inside a search is content. A completed query followed
            // by a condition ("search flights if prices drop") is ambiguous.
            if clause.range(of: #"\b(?:search(?: for)?|google|look up|find) (?:what|why|where|how|who|which)\b"#, options: .regularExpression) != nil { continue }
            return .hard
        }
        return .proceed
    }
}
