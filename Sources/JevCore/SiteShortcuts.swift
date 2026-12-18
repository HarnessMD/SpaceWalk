import Foundation

/// Only the transcript selects a step. The browser can supply a target id from this snapshot.
public protocol SiteResolving: Sendable {
    func siteTarget(_ target: SiteTarget, on screen: Observation) async -> String?
}

public enum SiteTarget: Sendable {
    case organic, channel(String), videos, popular, video(sorted: Bool), titledVideo(String)

    var name: String {
        switch self {
        case .organic: "the first result"
        case .channel: "the channel"
        case .videos: "Videos"
        case .popular: "Popular"
        case .video, .titledVideo: "the video"
        }
    }

    /// The step in words, for a dry run's list.
    var step: String {
        switch self {
        case .organic: "Open the first result"
        case .channel(let name): "Open \(name)’s channel"
        case .videos: "Open Videos"
        case .popular: "Sort by Popular"
        case .video: "Play the first video"
        case .titledVideo: "Play the named video"
        }
    }
}

enum SiteShortcuts {
    static let images: Set<String> = ["photo", "picture", "image"]
    static let files = images.union(["file", "folder", "document", "spreadsheet"])

    enum Step {
        case search(String, String, String)
        case target(SiteTarget)

        func candidate(on screen: Observation, using perception: any Perceiving) async -> Candidate? {
            switch self {
            case let .search(site, query, filter):
                guard let template = Config.site(option: site)?.search,
                      let encoded = query.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { return nil }
                let url = template.replacingOccurrences(of: "%s", with: encoded) + filter
                return Candidate(id: "c01", snapshotId: screen.snapshotId,
                                 action: .webSearch(url: url, query: query, site: site),
                                 expectedPostcondition: "Search results loaded")
            case .target(let target):
                guard !screen.unreadable, let resolver = perception as? any SiteResolving,
                      let id = await resolver.siteTarget(target, on: screen),
                      let element = screen.element(id: id) else { return nil }
                return Candidate(id: "c01", snapshotId: screen.snapshotId, action: .clickElement(elementId: id),
                                 targetElementId: id, expectedPostcondition: "Page changed", label: element.text)
            }
        }
    }

    static func video(_ raw: String) -> SiteTarget? {
        let words = StepCandidates.tokens(SpokenCommand.shortcut(raw)).joined(separator: " ")
        if words.wholeMatch(of: /(?:(?:play|open|start|click|watch) (?:on )?(?:the )?)?(?:first|top|1st) (?:video|result)(?: listed| here| on youtube)?/) != nil ||
           ["open youtube result one", "start with video number one", "youtube top result play", "pehla video chalao"].contains(words) {
            return .video(sorted: false)
        }
        guard let match = words.wholeMatch(of: /(?:play|open|click|select|watch) (?:on )?(?:the )?(.+?) (?:video|result)(?: on youtube)?/) else { return nil }
        let title = String(match.1)
        if ["first", "1st", "top", "first youtube", "first search", "very first"].contains(title) {
            return .video(sorted: false)
        }
        // "play the video", "play this video" and "play the fourth video" name no title. Never match those words against links.
        let untitled: Set<String> = ["the", "this", "that", "a", "an", "my", "it", "same", "current", "other", "another", "next", "last",
                                     "previous", "latest", "newest", "new", "popular", "most", "full", "whole", "random", "any", "some",
                                     "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth", "tenth",
                                     "2nd", "3rd", "4th", "5th", "6th", "7th", "8th", "9th", "10th", "youtube", "search", "one", "two", "three"]
        guard words.contains(" video"), !title.split(separator: " ").allSatisfy({ untitled.contains(String($0)) }) else { return nil }
        return .titledVideo(title)
    }

    static func plan(_ raw: String, host: String?) -> [Step]? {
        let request = SpokenCommand.shortcut(raw)
        let clauses = Questions.goalClauses(request)
        guard let first = clauses.first else { return nil }
        let phrase = first.trimmingCharacters(in: CharacterSet(charactersIn: " .?!"))
        let rest = clauses.dropFirst().map { StepCandidates.tokens($0).joined(separator: " ") }
        let google = ["open the first result", "open first result", "open the first link", "open first link"]
        let popular = ["find the most popular video", "sort by popular", "show the most popular video"]
        let play = ["open it", "play it", "open the first video", "play the first video"]
        let command = StepCandidates.tokens(phrase).joined(separator: " ")
        if host == "google.com", google.contains(command), rest.isEmpty { return [.target(.organic)] }
        if host == "youtube.com" {
            if rest.isEmpty, let target = video(phrase) { return [.target(target)] }
            if play.contains(command), rest.isEmpty { return [.target(.video(sorted: false))] }
            if popular.contains(command), rest.isEmpty || (rest.count == 1 && play.contains(rest[0])) {
                return [.target(.videos), .target(.popular)] + (rest.isEmpty ? [] : [.target(.video(sorted: true))])
            }
        }
        func capture(_ pattern: String) -> String? {
            guard let match = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive)
                .firstMatch(in: phrase, range: NSRange(phrase.startIndex..., in: phrase)),
                  let range = Range(match.range(at: 1), in: phrase) else { return nil }
            let value = String(phrase[range])
            return SlotResolver.hasContent(value, query: true) ? value : nil
        }
        if command != "google chrome", let query = capture(#"^(?:search google for|google(?: search(?: for)?)?) (.+)$"#),
           rest.isEmpty || (rest.count == 1 && google.contains(rest[0])) {
            return [.search("google", query, "")] + (rest.isEmpty ? [] : [.target(.organic)])
        }
        if let creator = capture(#"^(?:go to|open|find) (.+?)(?:['’]s)? (?:youtube )?channel(?: on youtube)?$"#),
           phrase.lowercased().contains("youtube") || host == "youtube.com" || rest.first.map(popular.contains) == true {
            var steps: [Step] = [.search("youtube", creator, Config.channelsFilter), .target(.channel(creator))]
            var tail = rest[...]
            let sorted = tail.first.map(popular.contains) == true
            if sorted {
                steps += [.target(.videos), .target(.popular)]
                tail.removeFirst()
            }
            if let next = tail.first, play.contains(next) { steps.append(.target(.video(sorted: sorted))); tail.removeFirst() }
            return tail.isEmpty ? steps : nil
        }
        guard rest.isEmpty else { return nil }
        if let creator = capture(#"^(?:(?:play|open|find) )?(?:the )?most popular (.+?) video on youtube$"#) {
            return [.search("youtube", creator, Config.viewsFilter), .target(.video(sorted: false))]
        }
        if let query = capture(#"^search youtube for (.+)$"#) {
            return [.search("youtube", query, "")]
        }
        if let query = capture(#"^play (.+) on youtube$"#) {
            return [.search("youtube", query, ""), .target(.video(sorted: false))]
        }
        return nil
    }
}
