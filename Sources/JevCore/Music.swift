import Foundation

public enum SpotifyControl: String, Codable, Sendable {
    case nowPlayingPlay, nowPlayingPause
    case play, pause, next = "next track", previous = "previous track"
}

extension StepCandidates {
    static func music(_ raw: String, on o: Observation) -> [Candidate]? {
        let request = SpokenCommand.shortcut(raw)
        let words = tokens(request)
        let spotify = o.app.bundleId == Config.spotifyID
        func step(_ action: Action, _ post: String, target: Element? = nil) -> [Candidate] {
            [Candidate(id: "c01", snapshotId: o.snapshotId, action: action,
                       targetElementId: target?.id, expectedPostcondition: post, label: target?.text)]
        }
        let buttons = o.elements.filter {
            $0.role == "button" && !$0.secure && !Config.isDenied(text: $0.text) && $0.fromPixels != true
        }
        let explicit = words.last == "spotify"
        var command = words
        if explicit {
            command.removeLast()
            if command.last == "on" { command.removeLast() }
        }
        if explicit, words.first == "play", ["on", "in"].contains(words.dropLast().last ?? ""),
           !SlotResolver.hasContent(words.dropFirst().dropLast(2).joined(separator: " ")) { return nil }
        let control: SpotifyControl? = switch command.joined(separator: " ") {
        case "play", "resume", "resume playback", "resume music": .play
        case "pause", "pause playback", "pause music": .pause
        case "next", "next song", "next track": .next
        case "previous", "previous song", "previous track": .previous
        default: nil
        }
        if words == ["play"] || words == ["pause"] {
            var result = step(.spotifySearch(query: words[0]), "Playback changed")
            result[0].spotifyControl = words == ["play"] ? .nowPlayingPlay : .nowPlayingPause
            return result
        }
        let otherPlayer = o.app.bundleId == "com.apple.Music" || o.pageHost == "youtube.com"
        if let control, explicit || (!otherPlayer && (spotify || !["next", "previous"].contains(command.joined(separator: " ")))) {
            var result = step(.spotifySearch(query: control.rawValue), "Spotify playback changed")
            result[0].spotifyControl = control
            return result
        }
        if words.first == "pause" || [["next", "song"], ["next", "track"]].contains(words) {
            guard !o.unreadable, spotify || o.app.bundleId == "com.apple.Music" || o.pageHost == "youtube.com" else { return nil }
            let labels = words.first == "pause" ? ["pause"] : ["next", "next track", "next song"]
            if let button = buttons.first(where: { labels.contains($0.text.lowercased()) }) {
                return step(.clickElement(elementId: button.id), "Playback changed", target: button)
            }
            if let menu = o.menus.first(where: { item in
                !Config.isMenuDenied(path: item.path) && labels.contains(item.path.components(separatedBy: "›").last?.trimmingCharacters(in: .whitespaces).lowercased() ?? "")
            }) { return step(.menuItem(id: menu.id, path: menu.path), "Playback changed") }
            return []
        }
        guard words.first == "play", words.count > 1 else { return nil }
        let named = words.count > 3 && words.dropLast().last == "on"
        guard named ? explicit : spotify && Playback.title(raw) != nil else { return nil }
        let query = request.split(whereSeparator: \.isWhitespace).dropFirst().dropLast(named ? 2 : 0).joined(separator: " ")
        guard SlotResolver.hasContent(query) else { return nil }
        let wanted = Set(tokens(query)).subtracting(["by", "the", "feat"])
        guard !wanted.isEmpty else { return [] }
        // An app-open step lets the action runner move its observation pin to Spotify.
        if !spotify {
            return step(.openApp(bundleId: Config.spotifyID, name: "Spotify"), "Spotify is frontmost")
        }
        if !o.unreadable {
            // Only a result-specific play button, never the player's global resume button.
            let matching = buttons.filter {
                let title = tokens($0.text)
                let track = Set(title.dropFirst())
                return title.first == "play" && wanted.isSubset(of: track)
            }
            if let top = matching.min(by: { $0.frame.y < $1.frame.y }) {
                return step(.clickElement(elementId: top.id), "Spotify is playing the requested song", target: top)
            }
        }
        return step(.spotifySearch(query: query), "Spotify shows search results for \(query)")
    }
}
