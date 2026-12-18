import Foundation

extension BrowserEditWorkflow {
    // A destination belongs to a specific workflow, never to typing in the focused field.
    static func namesTarget(_ text: String) -> Bool {
        let words = StepCandidates.tokens(text).joined(separator: " ")
        let destination = #"\b(?:in|into|on|to)\s+(?:the |my )?(?:mail|notes?|(?:google )?sheets?|cell|[a-z]{1,3}[1-9]\d*)\b"#
        let field = #"\b(?:(?:in|into) (?:\w+ )*(?:field|box|cell)|as (?:the )?postal code)\b"#
        let message = #"(?:^(?:(?:a|the|my) )?(?:reply|note)\b|\b(?:in|into|to|of) (?:\w+ )*(?:reply|note)\b)"#
        return [destination, field, message].contains { words.range(of: $0, options: .regularExpression) != nil }
    }

    static func tab(_ word: String) -> Tab? {
        let key = word.lowercased()
        if key == "last" { return .last }
        let words = ["one first 1st", "two second 2nd", "three third 3rd", "four fourth 4th", "five fifth 5th",
                     "six sixth 6th", "seven seventh 7th", "eight eighth 8th", "nine ninth 9th"]
        if let i = words.firstIndex(where: { $0.split(separator: " ").contains(Substring(key)) }) { return .number(i + 1) }
        guard let i = Int(key), (1...9).contains(i) else { return nil }
        return .number(i)
    }

    static func address(_ spoken: String) -> URL? {
        let s = spoken.replacingOccurrences(of: " dot ", with: ".", options: .caseInsensitive)
        guard !s.contains(where: { $0.isWhitespace || $0.isNewline || $0 == "\\" }),
              let url = URL(string: s.contains("://") ? s : "https://" + s, encodingInvalidCharacters: false),
              ["http", "https"].contains(url.scheme?.lowercased()), url.user == nil, url.password == nil,
              let host = url.host, host.range(of: #"^(?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,63}$"#,
                                              options: [.regularExpression, .caseInsensitive]) != nil else { return nil }
        return url
    }

    public static func match(_ raw: String) -> Self? {
        match(original: SpokenCommand.literalRequest(raw), command: SpokenCommand.shortcut(raw))
    }

    // Limit new hands-free starts to complete workflow phrasings. Avoid calling shortcut recursively.
    static func matchesAdditionalCommand(_ start: String, in raw: String) -> Bool {
        guard let first = start.split(separator: " ").first,
              ["dictate", "take", "give", "shut", "reopen", "bring", "show", "back", "forward", "put", "find", "look",
               "go", "jump", "follow", "write", "enter", "highlight", "insert", "last", "tab"].contains(first) else { return false }
        let original = SpokenCommand.literalRequest(raw)
        return match(original: original, command: original) != nil
    }

    private static func match(original: String, command raw: String) -> Self? {
        let command = raw.trimmingCharacters(in: CharacterSet(charactersIn: ".,?!"))
        let key = command.lowercased().replacingOccurrences(of: "’", with: "'")
        switch key {
        case "new browser tab", "open a new browser tab", "new tab", "open new tab", "open a new tab", "open another tab", "open a tab", "give me a fresh browser tab": return .newTab
        case "close tab", "close this tab", "close the tab", "close current tab", "close the current tab",
             "close my browser tab", "close this browser tab", "shut the current tab": return .close
        case "reopen tab", "reopen last tab", "reopen closed tab", "reopen the last tab", "reopen the last closed tab",
             "bring back the tab i closed", "undo closing that tab": return .reopen
        case "next tab", "go to next tab", "go to the next tab", "switch to next tab", "switch to the next tab": return .cycle(.next)
        case "previous tab", "go back one tab", "go to previous tab", "go to the previous tab", "switch to previous tab", "switch to the previous tab": return .cycle(.previous)
        case "back", "go back", "back one page", "take me back in the browser": return .back
        case "forward", "go forward", "forward one page", "take me ahead in browser history": return .forward
        case "reload", "refresh", "reload page", "refresh page", "reload this page", "refresh this page", "refresh the browser tab", "reload the page", "refresh the page": return .reload
        case "copy url", "copy the url", "copy page url", "copy the page url", "copy this page's url", "copy this url", "copy this link from the address bar",
             "copy the page address", "put this page's address on the clipboard": return .copyURL
        case "scroll up", "scroll up a page", "go up one screen", "page up": return .scroll(.up)
        case "scroll down", "scroll down a page", "go down one screen", "page down": return .scroll(.down)
        case "scroll top", "scroll to top", "scroll to the top", "scroll all the way up", "go to the top", "go to the top of this page", "jump to the top": return .edge(.top)
        case "scroll bottom", "scroll to bottom", "scroll to the bottom", "scroll all the way down", "go to the bottom", "go to the bottom of this page", "jump to the bottom": return .edge(.bottom)
        case "copy", "copy this", "copy this selection", "copy the selection", "put the highlighted text on my clipboard": return .copy
        case "paste", "paste here", "insert what i copied": return .paste
        case "undo", "undo that", "undo that change", "take back my last edit": return .undo
        case "select all", "highlight everything here", "select the whole document": return .selectAll
        default: break
        }

        func parts(_ pattern: String, in text: String = command) -> [String]? {
            guard let re = try? NSRegularExpression(pattern: "^" + pattern + "$", options: [.caseInsensitive, .dotMatchesLineSeparators]),
                  let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
            return (1..<m.numberOfRanges).compactMap { Range(m.range(at: $0), in: text).map { String(text[$0]) } }
        }
        if let p = parts(#"(?:dictate|take dictation)\s+(.+)"#, in: original) { return .dictate(p[0]) }
        if let p = parts(#"(?:type|enter|write)\s+(.+?) (?:in|into) (?:the )?(.+?) (?:field|box)[.?!]?"#, in: original) {
            guard SlotResolver.hasContent(p[0]) else { return nil }
            return .fill(label: p[1], text: p[0])
        }
        if key.hasPrefix("fill the screen ") { return nil }
        if let p = parts(#"fill (?:in )?(?:the )?(.+?)(?: field| box)? with (.+)"#, in: original)
            ?? parts(#"set (?:the )?(.+?) (?:field|box) to (.+)"#, in: original) {
            return .fill(label: p[0], text: p[1])
        }
        // Leave requests to compose a draft, capture a note or enter a call to their own routes.
        if key.hasPrefix("write "), key.range(of: #"^write (?:down |back |.*\b(?:email|draft|message|reply|announcement|sheet|note)\b)"#, options: .regularExpression) != nil { return nil }
        if key.hasPrefix("enter "), key == "enter full screen" || key.hasSuffix(" call") { return nil }
        if let p = parts(#"(?:type|write|enter)\s+(.+)"#, in: original) {
            guard SlotResolver.hasContent(p[0]), !namesTarget(p[0]) else { return nil }
            return .type(p[0])
        }
        if let p = parts(#"(?:go to|visit|open|navigate to) (.+)"#), let url = address(p[0]) { return .visit(url) }
        if let p = parts(#"(?:(?:go to|show|switch to|bring up) )?(?:the |my )?tab (?:number )?(\S+)"#), let n = tab(p[0]) { return .number(n) }
        if let p = parts(#"(?:(?:go to|show|switch to|bring up) )?(?:the |my )?(.+) tab"#) {
            if let n = tab(p[0]) { return .number(n) }
            if key.hasPrefix("switch to ") || key.hasPrefix("go to ") || key.hasPrefix("bring up ") { return .title(p[0]) }
        }
        if let p = parts(#"(?:switch to|go to|bring up|show) (?:the )?tab (?:named|called) (.+)"#) { return .title(p[0]) }
        if let p = parts(#"(?:find|look for|search for) (.+?) (?:on (?:this|the) page|here|in (?:this|the) page)"#)
            ?? parts(#"(?:search (?:this|the) page for|find in page) (.+)"#) { return .find(p[0]) }
        // An ordinal belongs to the site's result list, not a control named "first".
        if key.range(of: #"^(?:open|click|follow|tap) (?:on )?(?:the )?(?:first|second|third|last|next|previous|this .+|selected .+) link$"#, options: .regularExpression) != nil { return nil }
        if let p = parts(#"(?:click|open|follow|tap) (?:on )?(?:the )?(.+) link"#)
            ?? parts(#"(?:click|open|follow|tap) (?:the )?link (?:called|named) (.+)"#) { return .link(p[0]) }
        if let p = parts(#"(?:press|click|tap) (?:on )?(?:the )?(.+?) button"#) { return .button(p[0]) }
        if !["press enter", "press return", "press escape", "press tab"].contains(key),
           let p = parts(#"(?:click|tap|press) (?:on )?(?:the )?(.+)"#) { return .button(p[0]) }
        return nil
    }
}
