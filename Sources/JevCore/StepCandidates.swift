import Foundation

/// The actions a decider may pick from for one step, built by code from the screen and the user's
/// words. The decider picks an id and, for typed text, one of the user's own spans; it adds nothing.
///
/// What is never offered: a withheld or denied control, a password field, a control without a label
/// (nobody could say what it does; the focused field is the exception), and anything inside an app on the deny list. The safety gate still
/// judges whatever is picked.
public enum StepCandidates {
    /// Small enough for a local model's prompt. Clicks are cut first, the least related to the words.
    public static let cap = 40
    static let maxMenus = 8
    static let maxQueries = 3
    static let maxOtherApps = 5
    static let openingWords: Set<String> = ["open", "launch", "start", "switch", "go", "show", "bring"]

    public static func build(from o: Observation, words raw: String, spans: SpanSet, apps: [Config.AppEntry] = [], cap: Int = cap) -> [Candidate] {
        if cap > 0, let options = choice(raw, on: o) { return options }
        if cap > 0, let playback = music(raw, on: o) { return playback }
        if cap > 0, let file = document(raw, on: o) { return file }
        let said = Set(tokens(raw)), phrase = " " + tokens(raw).joined(separator: " ") + " "
        if cap > 0, let close = closeRequest(raw, apps: apps, screen: o) { return close }
        var actions: [(action: Action, target: Element?, payload: String?, post: String)] = []
        func add(_ action: Action, target: Element? = nil, payload: String? = nil, post: String) { actions.append((action, target, payload, post)) }

        for app in Config.apps where app.bundleId != o.app.bundleId && app.bundleId != "com.apple.systempreferences" {
            let names = app.spoken.components(separatedBy: ", ") + [app.name]
            if names.contains(where: { phrase.contains(" " + tokens($0).joined(separator: " ") + " ") }) {
                add(.openApp(bundleId: app.bundleId, name: app.name), post: "frontmost app is \(app.bundleId)")
            }
        }
        if !said.isDisjoint(with: openingWords) {
            for app in otherApps(apps, in: phrase) where app.bundleId != o.app.bundleId {
                add(.openApp(bundleId: app.bundleId, name: app.name), post: "frontmost app is \(app.bundleId)")
            }
        }
        for url in spans.urls.prefix(maxQueries) {
            if let address = Spans.toHttpURL(url.text) { add(.openSite(url: address, label: url.text), payload: url.text, post: "active tab host matches") }
        }
        if !said.isDisjoint(with: ["search", "google", "look", "find", "youtube", "wikipedia"]) {
            let named = Config.sites.filter { said.contains($0.option) }
            let site = named.first ?? Config.site(option: Config.defaultSearchSite)
            if let site, let template = site.search {
                for q in spans.payload.prefix(maxQueries) {
                    guard let encoded = q.text.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { continue }
                    add(.webSearch(url: template.replacingOccurrences(of: "%s", with: encoded), query: q.text, site: site.option), payload: q.text,
                        post: "active tab URL contains \(site.option) search for the query")
                }
            }
        }

        var clicks: [Element] = []
        if !o.unreadable {
            if let text = spans.payload.first?.text {
                // One per field: which words go in is the decider's separate pick among the spans.
                let fields = o.elements.filter { $0.editable && !$0.secure && !$0.text.isEmpty && !Config.isDenied(text: $0.text) }
                for f in fields { add(.typeText(text: text), target: f, payload: text, post: "the field contains the text") }
                // A field without a label, such as a note's body, can be typed into only while it has the focus.
                if let focused = o.focusedField, !focused.secure, !Config.isDenied(text: focused.label ?? "") { add(.typeText(text: text), payload: text, post: "the focused field contains the text") }
            }
            let menus = o.menus.filter { authorized($0.path, by: raw) }.map { ($0, overlap($0.path, said)) }.filter { $0.1 > 0 }
            for (menu, _) in menus.sorted(by: { $0.1 > $1.1 }).prefix(maxMenus) { add(.menuItem(id: menu.id, path: menu.path), post: "the menu command ran") }
            if o.focusedField?.secure != true { add(.pressEnter, post: "the screen changed") }
            add(.pressEscape, post: "the screen changed")
            for d in [ScrollDirection.down, .up] { add(.scroll(direction: d, amount: .page), post: "the view scrolled \(d.rawValue)") }
            if Config.browserBundleIds.contains(o.app.bundleId) { add(.goBack, post: "the previous page is shown") }
            for e in o.elements where !e.editable && !e.secure && !e.text.isEmpty && authorized(e.text, by: raw) {
                // Static text does nothing when clicked. Text only seen as pixels may be a button. Two buttons side by
                // side can be read as one line, so it is offered only when the request has every word of it, and
                // only when nothing was cut from the list: another like it could be in the rest.
                if e.role == "text", !(e.isRecognisedText && !o.truncated && isNamed(e.text, in: said)) { continue }
                if Policy.closesMoreThanATab(e, transcript: raw) { continue }
                clicks.append(e)
            }
        }
        // The best matches keep their reading order, so the same screen gives the same list.
        let room = max(0, cap - actions.count)
        for element in selectedClicks(clicks, room: room, said: said, phrase: phrase) {
            add(.clickElement(elementId: element.id), target: element, post: "the screen changed")
        }

        return actions.prefix(cap).enumerated().map { i, a in
            Candidate(id: String(format: "c%02d", i + 1), snapshotId: o.snapshotId, action: a.action, targetElementId: a.target?.id, payload: a.payload,
                      expectedPostcondition: a.post, label: a.target.map(\.text))
        }
    }

    /// Screen labels can identify a control, but cannot supply an instruction.
    static func authorized(_ label: String, by request: String) -> Bool {
        let categories = Set(LockedListGate.labelCategories(label).map(\.category))
        let requested = Set(LockedListGate.labelCategories(request).map(\.category))
        guard categories.isSubset(of: requested) else { return false }
        if LockedListGate.assentWords.contains(tokens(label)) || Config.isMenuDenied(path: label) && categories.isEmpty {
            return isNamed(label, in: Set(tokens(request)))
        }
        return true
    }

    /// A protected screen has no model fallback. Only direct, unambiguous commands run.
    static func localInput(_ raw: String, on o: Observation, spans: SpanSet, candidates: [Candidate]) -> Candidate? {
        let words = tokens(raw)
        guard !words.isEmpty, o.app.bundleId != Config.lockScreenBundleId else { return nil }
        let action: Action
        var payload: String?
        if [["enter"], ["return"], ["press", "enter"], ["press", "return"]].contains(words)
            || (words == ["send"] && LockedListGate.messagingApps.contains(o.app.bundleId.lowercased())) {
            action = .pressEnter
        } else if ["type", "write", "enter"].contains(words.first ?? ""),
                  let span = spans.payload.first(where: { $0.range == 1..<Transcript.tokens(raw).count }) {
            action = .typeText(text: span.text)
            payload = span.text
        } else {
            let exact = candidates.filter { candidate in
                switch candidate.action {
                case .openApp(_, let name): return words == ["open"] + tokens(name) || words == ["launch"] + tokens(name)
                case .clickElement: return words == ["click"] + tokens(candidate.label ?? "")
                default: return false
                }
            }
            return exact.count == 1 ? exact.first : nil
        }
        return Candidate(id: "local", snapshotId: o.snapshotId, action: action, payload: payload, expectedPostcondition: "Input delivered")
    }

    /// Only rank when clicks compete for space. Count each word once per eligible control.
    private static func selectedClicks(_ clicks: [Element], room: Int, said: Set<String>, phrase: String) -> [Element] {
        guard room > 0 else { return [] }
        guard clicks.count > room else { return clicks }
        let query = said.subtracting(["click", "the", "a", "an", "on", "button", "please"])
        let labels = clicks.map { tokens($0.text) }
        let matches = labels.map { query.intersection($0).sorted() }
        var frequency: [String: Int] = [:]
        for words in matches {
            for word in words { frequency[word, default: 0] += 1 }
        }
        let scores = clicks.indices.map { i -> Double in
            guard !matches[i].isEmpty else { return 0 }
            let weight = matches[i].reduce(0.0) { $0 + 1.0 / Double(frequency[$1, default: 1]) }
            let whole = " " + labels[i].joined(separator: " ") + " "
            return phrase.contains(whole) ? weight * 1.5 : weight
        }
        let ranked = clicks.indices.sorted { scores[$0] > scores[$1] }
        return ranked.prefix(room).sorted().map { clicks[$0] }
    }

    /// Installed apps the user named that are not in `Config.apps`, the longest name first. The lock screen is never a target.
    static func otherApps(_ apps: [Config.AppEntry], in phrase: String) -> [Config.AppEntry] {
        let known = Set(Config.apps.map { $0.bundleId.lowercased() })
        let named = apps.compactMap { app -> (app: Config.AppEntry, length: Int)? in
            let id = app.bundleId.lowercased(), name = tokens(app.name)
            guard !id.isEmpty, !name.isEmpty, id != Config.lockScreenBundleId, !known.contains(id) else { return nil }
            // "Microsoft Word" is also asked for as "Word".
            let short = name.count > 1 && ["microsoft", "adobe"].contains(name[0]) ? Array(name.dropFirst()) : name
            return [name, short].contains { phrase.contains(" " + $0.joined(separator: " ") + " ") } ? (app, name.count) : nil
        }
        return named.sorted { ($1.length, $0.app.name) < ($0.length, $1.app.name) }.prefix(maxOtherApps).map(\.app)
    }

    static func tokens(_ s: String) -> [String] {
        s.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map { $0.lowercased() }
    }

    private static let small: Set<String> = ["the", "a", "an", "to", "in", "on", "of", "and", "for", "it", "is"]
    static func isNamed(_ label: String, in said: Set<String>) -> Bool {
        let words = Set(tokens(label))
        return !words.subtracting(small).isEmpty && words.isSubset(of: said)
    }

    static func overlap(_ label: String, _ said: Set<String>) -> Int { Set(tokens(label)).intersection(said).count }
}

extension Observation {
    /// Nothing inside this app may be clicked or typed into. Opening another app is still fine.
    var unreadable: Bool { Config.denyApps.contains(app.bundleId) }
}
