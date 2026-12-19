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
            && !games.isDisjoint(with: words) && explicitMedia.isDisjoint(with: words)
    }

    private static let explicitMedia: Set<String> = ["youtube", "spotify", "music", "video", "result"]

    // Use the literal title. A model can recognize less regular word order but cannot supply new words.
    static func title(_ raw: String, picked: PickerResult? = nil) -> String? {
        let text = SpokenCommand.literalRequest(raw).trimmingCharacters(in: CharacterSet(charactersIn: " .?!,"))
            .replacingOccurrences(of: #"(?i)\s+(?:please|for me)$"#, with: "", options: .regularExpression)
        let query: String
        if let prefix = text.range(of: #"(?i)^(?:do\s+)?(?:play|put\s+on)\s+(?:me\s+)?(?:some\s+)?"#, options: .regularExpression) {
            query = String(text[prefix.upperBound...])
        } else if let suffix = text.range(of: #"(?i)\s+(?:play(?:\s+karo)?|bajao|chalao)$"#, options: .regularExpression) {
            query = String(text[..<suffix.lowerBound])
            // A control, another command's payload or conversational speech isn't a song title.
            let target = StepCandidates.tokens(query)
            guard let first = target.first, !SpokenCommand.startsCommand(target),
                  !nonTitles.contains(first), !target.contains("button") else { return nil }
        } else {
            guard let picked, picked.playProbability >= 0.5, picked.noneProbability <= picked.playProbability,
                  picked.confidence < 0.5 || ["music.play", "yt.play", "spotify.play"].contains(picked.bestId),
                  picked.routeHead != .hard, picked.routeHead != .plan,
                  picked.routeHead != nil || picked.multi <= PickerPolicy.multiThreshold else { return nil }
            if let slot = picked.slots["track"] ?? picked.slots["query"],
               let span = text.range(of: slot, options: .caseInsensitive),
               text[..<span.lowerBound].range(of: #"(?i)^(?:do |just |start |please |can |you |i want to |i wanna |let.s )*(?:play|put on|listen to|hear|playing)\s+(?:some |me )*$"#, options: .regularExpression) != nil,
               span.upperBound == text.endIndex {
                query = String(text[span])
            } else { return nil }
        }
        let words = StepCandidates.tokens(query)
        guard SlotResolver.hasContent(query), Questions.goalClauses(text).count == 1,
              games.isDisjoint(with: words),
              Set(words).isDisjoint(with: ["youtube", "spotify", "video", "videos", "result", "results", "netflix", "soundcloud", "pandora"]),
              !["it", "this", "that", "some", "something", "again", "along", "next", "previous", "the first one", "the next song", "don t", "dont", "do not"].contains(words.joined(separator: " ")),
              query.range(of: #"(?i)\b(?:apple music|you tube|with me|with you|a role|a part|along with|on music|in music|then|and (?:open|send|play|close|lock|quit))\b"#, options: .regularExpression) == nil
        else { return nil }
        return query
    }
}
