import Foundation

/// The router exchanges catalog IDs and strings. Only a validated, typed command reaches the runner.
public enum BrowserEditWorkflow: Codable, Equatable, Sendable {
    public enum Cycle: String, Codable, Sendable { case next, previous }
    public enum Edge: String, Codable, Sendable { case top, bottom }
    public enum Tab: Codable, Equatable, Sendable { case number(Int), last }

    case newTab, close, reopen, cycle(Cycle), number(Tab), title(String)
    case back, forward, reload, visit(URL), copyURL, find(String), scroll(ScrollDirection), edge(Edge)
    case link(String), button(String), fill(label: String, text: String)
    case type(String), dictate(String), copy, paste, undo, selectAll

    private var descriptor: (id: String, slots: [String: String], label: String) {
        switch self {
        case .newTab: ("web.new", [:], "New tab")
        case .close: ("web.close", [:], "Close tab")
        case .reopen: ("web.reopen", [:], "Reopen closed tab")
        case .cycle(let d): ("web.cycle", ["direction": d.rawValue], d == .next ? "Next tab" : "Previous tab")
        case .number(.last): ("web.number", ["index": "last"], "Last tab")
        case .number(.number(let n)): ("web.number", ["index": String(n)], "Switch to tab \(n)")
        case .title(let name): ("web.title", ["title": name], "Switch tabs")
        case .back: ("web.back", [:], "Go back")
        case .forward: ("web.forward", [:], "Go forward")
        case .reload: ("web.reload", [:], "Reload page")
        case .visit(let url): ("web.visit", ["domain": url.absoluteString == "https://" + (url.host ?? "") ? (url.host ?? "") : url.absoluteString], "Visit website")
        case .copyURL: ("web.url", [:], "Copy page address")
        case .find(let query): ("web.find", ["query": query], "Find in page")
        case .scroll(let d): ("web.scroll", ["direction": d.rawValue], "Scroll \(d.rawValue)")
        case .edge(let e): ("web.edge", ["edge": e.rawValue], "Scroll to \(e.rawValue)")
        case .link(let label): ("web.link", ["label": label], "Open link")
        case .button(let label): ("web.button", ["label": label], "Press button")
        case .fill(let label, let text): ("web.fill", ["label": label, "text": text], "Fill field")
        case .type(let text): ("edit.type", ["text": text], "Type text")
        case .dictate(let text): ("edit.dictate", ["text": text], "Dictate text")
        case .copy: ("edit.copy", [:], "Copy selection")
        case .paste: ("edit.paste", [:], "Paste")
        case .undo: ("edit.undo", [:], "Undo edit")
        case .selectAll: ("edit.select", [:], "Select all")
        }
    }

    public var id: String { descriptor.id }
    public var slots: [String: String] { descriptor.slots }
    var label: String { descriptor.label }
    /// The browsers the tab and page workflows run in.
    public static let browsers: Set<String> = ["com.google.Chrome", "com.apple.Safari"]

    public func supports(_ app: AppIdentity) -> Bool {
        id.hasPrefix("edit.") || Self.browsers.contains(app.bundleId)
    }

    /// Said with no browser in front, these go to the browser used last: they only ever mean a browser's tabs or history.
    public var followsBrowser: Bool {
        switch self {
        case .newTab, .close, .reopen, .cycle, .number, .back, .forward, .reload: true
        default: false
        }
    }

    public func candidate(on screen: Observation) -> Candidate {
        Candidate(id: id, snapshotId: screen.snapshotId, action: .workflow(self), expectedPostcondition: label)
    }

    public init?(id: String, slots: [String: String]) {
        guard slots.values.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { return nil }
        let direction = slots["direction"]?.lowercased() ?? ""
        switch id {
        case "web.new": self = .newTab
        case "web.close": self = .close
        case "web.reopen": self = .reopen
        case "web.cycle":
            guard let d = Cycle(rawValue: direction) else { return nil }
            self = .cycle(d)
        case "web.number":
            guard let index = slots["index"], let tab = Self.tab(index) else { return nil }
            self = .number(tab)
        case "web.title":
            guard let title = slots["title"] else { return nil }
            self = .title(title)
        case "web.back": self = .back
        case "web.forward": self = .forward
        case "web.reload": self = .reload
        case "web.visit":
            guard let domain = slots["domain"], let url = Self.address(domain) else { return nil }
            self = .visit(url)
        case "web.url": self = .copyURL
        case "web.find":
            guard let query = slots["query"] else { return nil }
            self = .find(query)
        case "web.scroll":
            guard let d = ScrollDirection(rawValue: direction) else { return nil }
            self = .scroll(d)
        case "web.edge":
            guard let e = Edge(rawValue: slots["edge"] ?? "") else { return nil }
            self = .edge(e)
        case "web.link", "web.button":
            guard let label = slots["label"] else { return nil }
            self = id == "web.link" ? .link(label) : .button(label)
        case "web.fill":
            guard let label = slots["label"], let text = slots["text"] else { return nil }
            self = .fill(label: label, text: text)
        case "edit.type", "edit.dictate":
            guard let text = slots["text"] else { return nil }
            self = id == "edit.type" ? .type(text) : .dictate(text)
        case "edit.copy": self = .copy
        case "edit.paste": self = .paste
        case "edit.undo": self = .undo
        case "edit.select": self = .selectAll
        default: return nil
        }
        guard slots.keys == self.slots.keys else { return nil }
    }
}

/// Adapter for the catalog router. Reject missing, unsupported or extra slots before dispatch.
public struct BrowserEditRegistry: Sendable {
    public init() {}

    public func candidate(id: String, slots: [String: String], on screen: Observation) -> Candidate? {
        guard let workflow = BrowserEditWorkflow(id: id, slots: slots), workflow.supports(screen.app),
              !screen.unavailable, !screen.blackedOut, !screen.unreadable else { return nil }
        return workflow.candidate(on: screen)
    }
}
