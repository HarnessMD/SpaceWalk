import Foundation

extension PIMWorkflow {
    public static func match(_ raw: String, now: Date = Date(), calendar: Calendar = .current) -> Self? {
        guard let (id, fields) = parse(raw) else { return nil }
        return Self(id: id, slots: fields, now: now, calendar: calendar)
    }

    /// Keep recognized commands with invalid dates local too. They fail before dispatch.
    static func parse(_ raw: String) -> (id: String, slots: [String: String])? {
        let literal = SpokenCommand.literalRequest(raw)
        let command = literal.trimmingCharacters(in: CharacterSet(charactersIn: ".,?! "))
        let key = command.lowercased().replacingOccurrences(of: "’", with: "'")
        switch key {
        case "show today's reminders", "what's due today in reminders", "open today in reminders", "show my reminders for today":
            return ("rem.today", [:])
        case "show my calendar for today", "what's on my calendar today", "take me to today in calendar",
             "show today's agenda", "show my agenda for today", "what's on my agenda today", "today's agenda":
            return ("cal.today", [:])
        case "what's my next meeting", "when is my next meeting", "what is my next meeting", "show the next event on my calendar",
             "show me my upcoming call", "show my next meeting", "next meeting":
            return ("cal.next", [:])
        case "open the link for my next call", "take me to my next meeting lobby", "open my upcoming video meeting",
             "join my next meeting", "join the next meeting", "join next meeting", "open my next meeting link":
            return ("cal.join", [:])
        case "open my mail inbox", "open my inbox", "open inbox", "show my inbox in apple mail", "go back to inbox in mail":
            return ("mail.inbox", [:])
        case "send this email", "send the current draft in mail", "send this message now in apple mail",
             "send this draft", "send the current email", "send this email now":
            return ("mail.send", [:])
        default: break
        }

        func groups(_ pattern: String) -> [String]? { pimGroups(command, pattern) }
        if key.contains("note") || key.hasPrefix("append ") {
            if let g = groups(#"(?:create|start|make) (?:a )?(?:new )?note (?:called|titled|named) (.+)"#) {
                return ("note.new", ["title": g[0]])
            }
            if let g = pimGroups(literal, #"(?:take|write|make|create) (?:a )?(?:new )?note (?:that|saying|with text|that says) (.+)"#)
                ?? groups(#"write down (.+) in notes"#) {
                return ("note.capture", ["text": g[0]])
            }
            if let g = groups(#"(?:open|show|bring up) (?:(?:my|the) )?note (?:called|named|titled) (.+)"#)
                ?? groups(#"(?:open|show|bring up) (?:(?:my|the) )?(.+) note"#) {
                // Do not swallow a second command as part of a note title, for example
                // "open the Notes app and create a new note".
                guard g[0].range(of: #"(?i)\b(?:then|and (?:create|make|open|show|write|send))\b"#,
                                 options: .regularExpression) == nil else { return nil }
                return ("note.open", ["title": g[0]])
            }
            if let g = groups(#"(?:search notes for|find notes mentioning) (.+)"#) ?? groups(#"look up (.+) in notes"#) {
                return ("note.search", ["query": g[0]])
            }
            if let g = groups(#"(?:add|append) (.+) to (?:(?:the|my) )?(.+) note"#) ?? groups(#"append (.+) to (.+)"#) {
                return ("note.append", ["text": g[0], "title": g[1]])
            }
        }

        if key.contains("remind") || key.hasSuffix(" list") {
            if let g = groups("(?:add|put) (.+) (?:to|on) (?:my )?(.+?)(?: list| in reminders)(?: (\(PIMTime.when)))?") {
                if !g[2].isEmpty { return ("rem.due", ["text": g[0], "list": g[1], "datetime": g[2]]) }
                return ("rem.list", ["text": g[0], "list": g[1]])
            }
            if let g = groups("(\(PIMTime.when))[,]? remind me to (.+)") ?? groups("remind me (\(PIMTime.when)) to (.+)") {
                return ("rem.due", ["datetime": g[0], "text": g[1]])
            }
            if let g = pimGroups(literal, #"(?:remind me|(?:make|set|create) a reminder) to (.+)"#)
                ?? groups(#"add (.+) to reminders"#) {
                var text = g[0]
                var fields: [String: String] = [:]
                if let list = pimGroups(text, #"(.+) (?:on|in|to) (?:my )?(.+) list[.?!]?"#) {
                    text = list[0]; fields["list"] = list[1]
                }
                if let date = pimGroups(text, "(.+?) (\(PIMTime.when))[.?!]?") {
                    text = date[0]; fields["datetime"] = date[1]
                }
                fields["text"] = text
                return (fields["datetime"] != nil ? "rem.due" : fields["list"] != nil ? "rem.list" : "rem.add", fields)
            }
        }

        if ["schedule ", "put ", "book ", "create ", "add "].contains(where: key.hasPrefix),
           let g = groups("(?:schedule|put|book|create|add) (?:an? event (?:called|named) )?(.+?) (\(PIMTime.when))(?: for (\(PIMTime.amount)))?") {
            var title = g[0].replacingOccurrences(of: #"(?i) on my calendar$"#, with: "", options: .regularExpression)
            var duration = g[2].isEmpty ? "30 minutes" : g[2]
            if let d = pimGroups(title, "(\(PIMTime.amount)) (?:for )?(.+)") {
                duration = d[0]; title = d[1]
            }
            guard key.hasPrefix("schedule ") || key.hasPrefix("book ") || key.contains("calendar") || key.contains("event ") else { return nil }
            return ("cal.new", ["title": title, "duration": duration, "datetime": g[1]])
        }

        if key.contains("mail") || key.hasPrefix("compose ") {
            if let g = groups(#"(?:search (?:apple )?mail for|find emails about) (.+)"#) ?? groups(#"look up (.+) in (?:apple )?mail"#) {
                return ("mail.search", ["query": g[0]])
            }
            if let g = pimGroups(literal, #"(?:draft|write|compose) (?:(?:an? )?(?:email|mail) )?to (.+?) (?:titled|with (?:the )?subject|about) (.+?) (?:saying|(?:and |with )?body) (.+)"#) {
                return ("mail.draft", ["person": g[0], "subject": g[1], "text": g[2]])
            }
        }
        if key.contains("reply") || key.hasPrefix("write back ") {
            if let g = pimGroups(literal, #"(?:(?:draft|write|start) a )?reply (?:saying|that says|with) (.+)"#)
                ?? groups(#"write back (.+) but leave it as a draft"#) {
                return ("mail.reply", ["text": g[0]])
            }
        }
        return nil
    }
}
