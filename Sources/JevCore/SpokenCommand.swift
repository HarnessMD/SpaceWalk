import Foundation

/// First pass for hands-free speech. Only the local picker may inspect an unrecognized phrase.
public enum SpokenCommand {
    public static func likely(_ pick: PickerResult?) -> Bool {
        guard let pick, !pick.bestId.isEmpty, pick.bestId != "none", pick.routeHead != .some(.none),
              pick.noneProbability < pick.confidence else { return false }
        return pick.confidence >= 0.8
    }

    public static func confident(_ pick: PickerResult?) -> Bool {
        // Lowest threshold in the v3 sweep with no additional withdrawn requests.
        likely(pick) && (pick?.confidence ?? 0) >= 0.95
    }

    /// Accepted as the whole phrase only, so "play with the dog" stays out.
    private static let wholeMusicCommands: Set<String> = ["play music", "play some music", "play my music", "play a song",
                                                          "pause", "pause the music", "next song", "previous song"]

    /// Only for ordinary unnamed speech outside the follow-up window.
    public static func acceptsUnnamed(_ text: String, matchesRule: Bool, pick: PickerResult?) -> Bool {
        if wholeMusicCommands.contains(Transcript.normalize(text)) { return true }
        guard let pick else { return matchesRule }
        if matchesRule, text.range(of: #"(?i)\b(undo|take back)\b"#, options: .regularExpression) != nil,
           ["undo", "undo that", "undo this", "undo that change", "undo the last change",
            "take back my last edit"].contains(Transcript.normalize(shortcut(text))) { return true }
        let risky = text.lowercased().range(
            of: #"\b(send|sends|sending|text|email|mail|message|reply|forward|post|tweet|share|delete|remove|erase|trash|clear|wipe|empty|pay|buy|order|purchase|transfer|book|subscribe|bhejo|bhej|hatao|hata|mita|kharid)\b"#,
            options: .regularExpression
        ) != nil || pick.bestId.range(
            of: "send|post|reply|respond|forward|delete|trash|remove|erase|empty|pay|buy|order|share|unsubscribe",
            options: .regularExpression
        ) != nil
        if risky { return pick.noneProbability < 0.005 }
        return pick.noneProbability < (matchesRule ? 0.5 : 0.1)
    }

    /// The request in what was heard, without the name, or nil when it isn't for SpaceWalk.
    public static func request(in raw: String, recentRequest: Bool = false) -> String? {
        var words = raw.split(whereSeparator: \.isWhitespace).map(String.init)
        var plain = words.map(Transcript.normalizeToken)
        // "open notes, SpaceWalk": the name at the end goes, and what is left must still start like a command.
        let originalCount = words.count
        for n in [1, 2] where plain.count > n && name(plain[(plain.count - n)...]) == n { words.removeLast(n); plain.removeLast(n); break }
        var i = 0
        while i < plain.count, fillers.contains(plain[i]) { i += 1 }
        if let n = name(plain[i...]) {
            i += n
            while i < plain.count, plain[i].isEmpty { i += 1 }
            return rest(words[i...])
        }
        for ask in politeAsks where plain[i...].starts(with: ask) { i += ask.count; break }
        while i < plain.count, fillers.contains(plain[i]) { i += 1 }
        let said = plain[i...]
        if let text = rest(words[i...]), let recovery = RecoveryCommand.parse(text) {
            let named = words.count != originalCount
            let standard = ["undo", "redo", "go back"].contains(Transcript.normalize(text))
            return named || recentRequest || standard || recovery == .stop ? text : nil
        }
        guard let verb = said.first, said.count >= 2 || alone.contains(verb) else { return nil }
        if ["choose", "pick", "tick"].contains(verb) {
            let target = said.dropFirst().drop(while: { $0 == "the" })
            guard let word = target.first, !["up", "out", "apart", "on", "off", "a", "your", "to", "me", "it"].contains(word),
                  target.count <= 8 else { return nil }
            if verb == "pick" && !["first", "second", "last"].contains(word)
                && !target.contains("from") && said.dropFirst().first != "the" { return nil }
            return rest(words[i...])
        }
        if verb == "play", said.count > 1 {
            var playback = said
            if playback.last == "please" { playback = playback.dropLast() }
            if playback.suffix(2).elementsEqual(["for", "me"]) { playback = playback.dropLast(2) }
            guard playback.count > 3, playback.dropLast().last == "on", ["spotify", "youtube"].contains(playback.last ?? "") else { return nil }
        }
        if verb == "pause", said.count > 1, !["pause music", "pause playback", "pause spotify"].contains(said.joined(separator: " ")) { return nil }
        let start = said.prefix(2).joined(separator: " ")
        if !verbs.contains(verb), !pairs.contains(start), let text = rest(words[i...]),
           SystemWorkflow.parse(text) != nil { return text }
        guard !sayings.contains(start) else { return nil }
        guard verbs.contains(verb) || pairs.contains(start) || ComposeRequest.match(raw) != nil || BrowserEditWorkflow.matchesAdditionalCommand(start, in: raw) || PIMWorkflow.parse(raw) != nil else { return nil }
        return rest(words[i...])
    }

    /// Drop a spoken preamble without rejoining words or trimming the end of literal text.
    static func literalRequest(_ raw: String) -> String {
        let words = raw.split(whereSeparator: \.isWhitespace)
        let plain = words.map { Transcript.normalizeToken(String($0)) }
        var i = 0
        func skipFillers() { while i < plain.count, fillers.contains(plain[i]) { i += 1 } }
        skipFillers()
        if let n = name(plain[i...]) { i += n; skipFillers() }
        let question = politeAsks.contains(Array(plain[i...].prefix(2)))
        if question { i += 2; skipFillers() }
        guard i < words.count else { return "" }
        let body = raw[words[i].startIndex...]
        return String(question && body.last == "?" ? body.dropLast() : body)
    }

    /// Strip courtesy words only for shortcut matching. Keep dictated text and its spans intact.
    static func shortcut(_ raw: String) -> String {
        var words = (request(in: raw) ?? raw).split(whereSeparator: \.isWhitespace).map(String.init)[...]
        while let first = words.first, fillers.contains(Transcript.normalizeToken(first)) { words = words.dropFirst() }
        if politeAsks.contains(words.prefix(2).map(Transcript.normalizeToken)) { words = words.dropFirst(2) }
        while let first = words.first, fillers.contains(Transcript.normalizeToken(first)) { words = words.dropFirst() }
        while let last = words.last {
            if Transcript.normalizeToken(last) == "please" { words = words.dropLast() }
            else if words.suffix(2).map(Transcript.normalizeToken) == ["for", "me"] { words = words.dropLast(2) }
            else { break }
        }
        return words.joined(separator: " ")
    }

    public static func startsWithPlay(_ raw: String) -> Bool {
        shortcut(raw).split(whereSeparator: \.isWhitespace).first.map { Transcript.normalizeToken(String($0)) } == "play"
    }

    /// Keep names in recognized dictation. For a later mention, never detach a
    /// possible command from its surrounding conversation.
    public static func addressed(_ raw: String) -> (named: Bool, request: String?) {
        let parsed = request(in: raw)
        if isNamed(raw) { return (true, parsed) }
        if let remainder = removingMention(raw) {
            if let parsed { return (true, parsed) }
            if let command = request(in: remainder) { return (true, command) }
            return (false, nil)
        }
        return (false, parsed)
    }

    public static func removingMention(_ raw: String) -> String? {
        var words = raw.split(whereSeparator: \.isWhitespace)
        let plain = words.map { Transcript.normalizeToken(String($0)) }
        for i in plain.indices {
            guard let count = name(plain[i...]) else { continue }
            words.removeSubrange(i..<(i + count))
            return words.joined(separator: " ")
        }
        return nil
    }

    /// Whether it starts with the name, apart from small words before it.
    public static func isNamed(_ raw: String) -> Bool {
        name(raw.split(whereSeparator: \.isWhitespace).map { Transcript.normalizeToken(String($0)) }.drop { fillers.contains($0) }) != nil
    }

    /// "stop", also with the name or a few small words around it ("no, stop that", "SpaceWalk, stop please").
    /// Wider than a request on purpose: stopping too often does no harm.
    public static func isStop(_ raw: String) -> Bool {
        let small: Set<String> = ["", "no", "please", "it", "that", "hey", "ok", "okay", "now", "spacewalk", "space", "walk"]
        let words = Transcript.tokens(raw).map(Transcript.normalizeToken).filter { !small.contains($0) }
        guard !words.isEmpty else { return false }
        return words.allSatisfy { $0 == "stop" } || Spans.isKillPhrase(words.joined(separator: " ")) || isMute(raw)
    }

    /// "no" on its own, which answers No to a card that is waiting. There is no spoken Yes.
    public static func isNo(_ raw: String) -> Bool {
        ["no", "no thanks", "no thank you", "don't", "no don't", "don't do that", "no don't do that"]
            .contains(Transcript.normalize(raw.replacingOccurrences(of: "’", with: "'")))
    }

    public static func isWake(_ raw: String) -> Bool {
        guard isNamed(raw), let body = request(in: raw) else { return false }
        return ["wake", "wake up", "wake up please", "please wake up", "start listening", "listen", "resume listening"]
            .contains(Transcript.normalize(body))
    }

    /// Voice sleep keeps only the on-device wake check active.
    public static func isMute(_ raw: String) -> Bool {
        ["stop listening", "mute yourself"].contains(Transcript.normalize(request(in: raw) ?? raw))
    }

    private static func rest(_ words: ArraySlice<String>) -> String? {
        let text = words.joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: " ,"))
        return Transcript.normalize(text).isEmpty ? nil : text
    }

    /// How many words at the start are the name: recognizers write it as one word or two.
    private static func name(_ words: ArraySlice<String>) -> Int? {
        if words.first == "spacewalk" { return 1 }
        return words.starts(with: ["space", "walk"]) ? 2 : nil
    }

    private static let fillers: Set<String> = ["", "um", "uh", "er", "ok", "okay", "hey", "hi", "so", "now", "please", "and", "then", "alright"]
    private static let politeAsks: [[String]] = [["can", "you"], ["could", "you"], ["would", "you"], ["will", "you"]]
    static func startsCommand(_ words: [String]) -> Bool {
        verbs.contains(words.first ?? "") || pairs.contains(words.prefix(2).joined(separator: " "))
    }

    private static let verbs: Set<String> = [
        "open", "launch", "close", "quit", "search", "google", "click", "press", "tap", "select", "type", "scroll",
        "switch", "create", "delete", "remove", "send", "reply", "save", "copy", "paste", "undo", "redo", "zoom", "refresh",
        "reload", "download", "email", "schedule", "minimize", "maximize", "rename", "navigate", "visit", "play", "pause",
        "unmute", "mute", "submit", "skip", "message", "tell",
    ]
    /// Verbs people say all day count only with the word that makes them a command.
    private static let pairs: Set<String> = [
        "go to", "go back", "go forward", "look up", "turn on", "turn off", "turn up", "turn down", "new tab", "new window", "new note",
        "set a", "set the", "start a", "start the", "take a", "make a", "write a", "write an", "add a", "add an", "find the", "show me",
        "show the", "log in", "sign in", "fill in", "fill out", "next song", "next track", "next tab", "next page", "previous tab", "previous page", "remind me",
        "bring up", "full screen", "message my", "book a", "move the", "read the", "choose the", "pick the",
    ]
    /// Start like a command and almost never are one.
    private static let sayings: Set<String> = ["open up", "close enough", "press on", "play along", "save it", "skip it", "tap out", "switch gears", "send help",
        "tell me", "tell him", "tell her", "tell them", "tell you", "tell your", "tell us", "tell it", "message received", "message from"]
    private static let alone: Set<String> = ["undo", "redo", "refresh", "reload", "copy", "paste", "pause", "play", "minimize"]
}
