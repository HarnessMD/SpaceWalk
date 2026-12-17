import Foundation

extension StepCandidates {
    static func music(_ raw: String, on o: Observation) -> [Candidate]? {
        let request = SpokenCommand.request(in: raw) ?? raw
        let words = tokens(request)
        let spotify = o.app.bundleId == "com.spotify.client"
        func step(_ action: Action, _ post: String, target: Element? = nil) -> [Candidate] {
            [Candidate(id: "c01", snapshotId: o.snapshotId, action: action,
                       targetElementId: target?.id, expectedPostcondition: post, label: target?.text)]
        }
        let buttons = o.elements.filter {
            $0.role == "button" && !$0.secure && !Config.isDenied(text: $0.text) && $0.fromPixels != true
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
        guard words.first == "play", words.count > 3, words.dropLast().last == "on",
              let site = words.last, ["spotify", "youtube"].contains(site) else { return nil }
        let query = request.split(whereSeparator: \.isWhitespace).dropFirst().dropLast(2).joined(separator: " ")
        guard !tokens(query).isEmpty, let encoded = query.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { return [] }
        if site == "youtube", let template = Config.site(option: site)?.search {
            return step(.webSearch(url: template.replacingOccurrences(of: "%s", with: encoded), query: query, site: site), "YouTube shows the requested search")
        }
        if spotify, !o.unreadable {
            // Only a result-specific play button, never the player's global resume button.
            let matching = buttons.filter {
                let title = tokens($0.text)
                return title.first == "play" && title.dropFirst().starts(with: tokens(query))
            }
            if let top = matching.min(by: { $0.frame.y < $1.frame.y }) {
                return step(.clickElement(elementId: top.id), "Spotify is playing the requested song", target: top)
            }
        }
        return step(.spotifySearch(query: query), "Spotify shows search results for \(query)")
    }
}
