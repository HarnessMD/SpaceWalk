import Foundation

public enum Player: Sendable {
    case spotify, music, youtube, spotifyWeb, musicWeb

    static func front(_ seen: Observation) -> Player? {
        if seen.app.bundleId == Config.spotifyID { return .spotify }
        if seen.app.bundleId == "com.apple.Music" { return .music }
        switch seen.pageHost {
        case "youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com": return .youtube
        case "open.spotify.com", "spotify.com": return .spotifyWeb
        case "music.apple.com": return .musicWeb
        default: return nil
        }
    }
}

public protocol PlayerResolving: Sendable {
    func backgroundPlayer() async -> Player
}

enum Playback {
    private static let games: Set<String> = [
        "game", "games", "chess", "checkers", "poker", "solitaire", "minecraft", "fortnite",
        "roblox", "tennis", "football", "basketball", "soccer", "cards", "cricket", "scrabble",
    ]

    private static let nonTitles: Set<String> = [
        "auto", "hit", "push", "touch", "write", "enter", "dictate", "text", "find", "look", "show", "choose",
        "i", "you", "we", "they", "let", "lets", "how", "what", "can", "will", "did", "why", "don", "never",
    ]

    static func game(_ words: [String]) -> Bool {
        (words.first == "play" || words.starts(with: ["put", "on"]) || words.last == "play")
            && gameTarget(words) && explicitMedia.isDisjoint(with: words)
    }

    private static func gameTarget(_ words: [String]) -> Bool {
        // "Wicked Game" and "House of Cards" aren't requests to play a game.
        let target = words.drop(while: { ["play", "put", "on", "some", "a", "the", "me"].contains($0) })
        return target.first.map(games.contains) == true || target.starts(with: ["video", "game"])
    }

    private static let explicitMedia: Set<String> = ["youtube", "spotify", "music", "video", "result"]

    private static func otherRequest(_ query: String, _ words: [String]) -> Bool {
        // Don't forward a second instruction to the player's search box.
        if query.range(of: #"[.!?;]\s|[\r\n]"#, options: .regularExpression) != nil { return true }
        let clauses = StepCandidates.tokens(query.replacingOccurrences(of: ",", with: " and "))
        for i in clauses.indices where clauses[i] == "and" {
            let tail = Array(clauses.dropFirst(i + 1).drop(while: { $0 == "please" }))
            if SpokenCommand.startsCommand(tail) || ["turn", "set", "text", "write", "call", "show", "start", "put", "add", "lock"].contains(tail.first ?? "") {
                return true
            }
        }
        let value = words.joined(separator: " ")
        return value.range(of: #"\bvolume\b|^(?:it|this|that|them|this song|that song|from the beginning|(?:the )?(?:first|second|third|next|previous|last) (?:one|song|track))(?: again)?$"#, options: .regularExpression) != nil
    }

    // A title can be or begin with one of these words ("Nevermind", "No Scrubs"). A repair
    // after its start must not turn the entire transcript into a search.
    private static func interrupted(_ words: [String]) -> Bool {
        if words.last == "by" || words.last == "the" { return true }
        let title = words.joined(separator: " ")
        let marker = #"\b(?:wait|forget it|never ?mind|never mine|no|actually|sorry|instead|i mean)\b"#
        guard let match = title.range(of: marker, options: .regularExpression) else { return false }
        return match.lowerBound != title.startIndex
    }

    // A picker can drop a trailing "no" from its slot and execute the old title anyway.
    // RequestGuard has already extracted any explicit replacement command.
    static func withdrawn(_ words: [String]) -> Bool {
        let command = words.drop(while: { $0 == "do" })
        let count = command.starts(with: ["put", "on"]) ? 2 : 1
        guard count == 2 || command.first == "play" else { return false }
        let target = Array(command.dropFirst(count).drop(while: { $0 == "me" || $0 == "some" }))
        guard interrupted(target) else { return false }
        let text = target.joined(separator: " ")
        return text.range(of: #"\s(?:forget it|never ?mind|never mine|i mean|oh wait|no wait)\b|\b(?:wait|no|actually|sorry|instead|by|the)$"#, options: .regularExpression) != nil
    }

    private static let musicWords: Set<String> = ["gaana", "gaane", "gana", "gane", "song", "songs", "music"]
    private static let genres: Set<String> = [
        "jazz", "lofi", "rock", "pop", "blues", "salsa", "rap", "reggae", "classical", "metal", "techno", "edm",
    ]

    private static func pickedPlay(_ picked: PickerResult?) -> Bool {
        guard let picked, picked.playProbability >= 0.5, picked.noneProbability <= picked.playProbability,
              picked.confidence < 0.5 || ["music.play", "yt.play", "spotify.play"].contains(picked.bestId)
        else { return false }
        return picked.routeHead != nil || picked.multi <= PickerPolicy.multiThreshold
    }

    // Use the literal title. A model can recognize less regular word order but cannot supply new words.
    static func title(_ raw: String, picked: PickerResult? = nil) -> String? {
        guard picked?.routeHead != .hard, picked?.routeHead != .plan else { return nil }
        let text = SpokenCommand.literalRequest(raw).trimmingCharacters(in: CharacterSet(charactersIn: " .?!,"))
            .replacingOccurrences(of: #"(?i)\s+(?:please|for me)$"#, with: "", options: .regularExpression)
        let query: String
        if let prefix = text.range(of: #"(?i)^(?:do\s+)?(?:play|put\s+on)\s+(?:me\s+)?(?:some\s+)?"#, options: .regularExpression) {
            if let picked, picked.routeHead == .some(.none) || !pickedPlay(picked) { return nil }
            query = String(text[prefix.upperBound...])
            if StepCandidates.tokens(String(text[prefix])).contains("put") {
                // Even "put on some jazz" scores near zero on pass 2. Keep the exact rule,
                // excluding settings, reminders and lists before consulting any picker.
                let words = StepCandidates.tokens(query)
                let target = words.joined(separator: " ")
                let setting = #"^(?:(?:my|the|a) )?(?:do not disturb|dnd|(?:dark|light|airplane|flight|focus|silent|sleep|theater) mode|subtitles?|captions?|wi fi|wifi|bluetooth|low power|night shift)\b"#
                let organizer = #"\b(?:calendar|reminders?|to do|todo|list|schedule)\b"#
                guard target.range(of: setting, options: .regularExpression) == nil,
                      target.range(of: organizer, options: .regularExpression) == nil,
                      !musicWords.isDisjoint(with: words) || !genres.isDisjoint(with: words) || pickedPlay(picked) else { return nil }
            }
        } else if let suffix = text.range(of: #"(?i)\s+(?:play(?:\s+karo)?|bajao|chalao)$"#, options: .regularExpression) {
            query = String(text[..<suffix.lowerBound])
            // A control, another command's payload or conversational speech isn't a song title.
            let target = StepCandidates.tokens(query)
            // "Chalao" also starts appliances. Named apps have already gone through openRequest.
            if text[suffix].lowercased().hasSuffix("chalao"), musicWords.isDisjoint(with: target),
               !pickedPlay(picked) { return nil }
            guard let first = target.first, !SpokenCommand.startsCommand(target),
                  !nonTitles.contains(first), !target.contains("button") else { return nil }
        } else {
            guard let picked, pickedPlay(picked) else { return nil }
            if let slot = picked.slots["track"] ?? picked.slots["query"],
               let span = text.range(of: slot, options: .caseInsensitive),
               text[..<span.lowerBound].range(of: #"(?i)^(?:do |just |start |please |can |you |i want to |i wanna |let.s )*(?:play|put on|listen to|hear|playing)\s+(?:some |me )*$"#, options: .regularExpression) != nil,
               span.upperBound == text.endIndex {
                query = String(text[span])
            } else { return nil }
        }
        let words = StepCandidates.tokens(query)
        guard SlotResolver.hasContent(query), Questions.goalClauses(text).count == 1,
              words.dropFirst().allSatisfy({ !RequestGuard.conditionWords.contains($0) }),
              !interrupted(words), !gameTarget(words), !otherRequest(query, words),
              Set(words).isDisjoint(with: ["youtube", "spotify", "video", "videos", "result", "results", "netflix", "soundcloud", "pandora"]),
              !["it", "this", "that", "some", "something", "again", "along", "next", "previous", "the first one", "the next song", "don t", "dont", "do not"].contains(words.joined(separator: " ")),
              query.range(of: #"(?i)\b(?:apple music|you tube|with me|with you|a role|a part|along with|on music|in music|then)\b"#, options: .regularExpression) == nil
        else { return nil }
        return query
    }
}
