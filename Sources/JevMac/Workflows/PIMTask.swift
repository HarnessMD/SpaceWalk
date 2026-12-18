import AppKit
import JevCore

struct PIMFailure: Error {
    let token: String
    let detail: String

    init(_ token: String, _ detail: String = "I couldn’t verify the result.") {
        self.token = token
        self.detail = detail
    }
}

/// The app identity is checked again before each write. A timeout or missing acknowledgement
/// is terminal, particularly for sends, appends and creation.
struct PIMTask: Sendable {
    let workflow: PIMWorkflow
    let origin: AppIdentity
    let enabled: @Sendable () -> Bool
    var bundle: String { workflow.bundleID }

    func check() throws {
        try Task.checkCancellation()
        guard enabled(), Apps.frontmost().bundleId != Config.lockScreenBundleId else {
            throw PIMFailure("interrupted", "The action was interrupted.")
        }
    }

    func front() throws -> pid_t {
        try check()
        let app = Apps.frontmost()
        guard app.bundleId == bundle, app.pid > 0, !Apps.keyboardIsOurs else {
            throw PIMFailure("focus_changed", "The front app changed.")
        }
        return app.pid
    }

    func verify(_ token: String, _ test: () -> Bool) async throws {
        let end = Mono.now() + 1
        repeat {
            try check()
            if test() { return }
            try await Task.sleep(for: .milliseconds(40))
        } while Mono.now() < end
        throw PIMFailure(token)
    }

    func perform() async throws -> VerificationEvidence {
        try check()
        guard Apps.frontmost().isSame(as: origin) else { throw PIMFailure("app_changed", "The front app changed.") }
        switch workflow {
        case .compose: throw PIMFailure("wrong_action")
        case .send, .reply:
            guard origin.bundleId == bundle else { throw PIMFailure("mail_focus", "Mail isn’t in front.") }
        case .join, .event:
            return try await calendarAction()
        default:
            guard await Apps.activate(bundleId: bundle, name: "") else { throw PIMFailure("launch", "The app didn’t open.") }
            try await verify("activation") { (try? front()) != nil && AX.focusedWindow(AX.app(Apps.frontmost().pid)) != nil }
        }
        switch workflow {
        case .compose: throw PIMFailure("wrong_action")
        case .searchNotes(let query), .searchMail(let query):
            try await search(query)
        case .inbox, .remindersToday:
            let title = workflow == .inbox ? "Inbox" : "Today"
            try shortcut("1")
            try await verify("sidebar_selection") { selected(title) }
        case .newNote, .capture, .openNote, .append:
            try await notes()
        case .reminder(let text, let due, let list):
            try await reminder(text, due: due, list: list)
        case .agenda, .nextMeeting, .join, .event:
            return try await calendarAction()
        case .draft, .reply, .send:
            try await mail()
        }
        return .fieldValue
    }

    func shortcut(_ character: String, flags: Modifiers = .command) throws {
        let pid = try front()
        let down = try CGEventFactory.make(.keyDown(.character(character), modifiers: flags))
        let up = try CGEventFactory.make(.keyUp(.character(character), modifiers: flags))
        down.postToPid(pid)
        up.postToPid(pid)
    }

    func selected(_ title: String) -> Bool {
        guard let pid = try? front(), let window = AX.focusedWindow(AX.app(pid)) else { return false }
        func matches(_ element: AXUIElement) -> Bool {
            [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].contains { attr in
                guard let name = AX.string(element, attr) else { return false }
                return name == title || name.hasPrefix(title + " (") || name.hasPrefix(title + ",")
            }
        }
        if matches(window) { return true }
        return AX.find(in: window, maxNodes: 200, skipInto: ["AXWebArea", kAXTextAreaRole]) { element, role in
            guard AX.bool(element, kAXSelectedAttribute) == true ||
                  (role == kAXRadioButtonRole && AX.bool(element, kAXValueAttribute) == true) else { return false }
            return matches(element) || AX.find(in: element, maxNodes: 15) { item, _ in matches(item) } != nil
        } != nil
    }

    private func search(_ query: String) async throws {
        try shortcut("f", flags: [.command, .option])
        func field() -> AXUIElement? {
            guard let pid = try? front(), let el = AX.element(AX.app(pid), kAXFocusedUIElementAttribute),
                  AX.string(el, kAXSubroleAttribute) == "AXSearchField" else { return nil }
            return el
        }
        try await verify("search_focus") { field() != nil }
        guard let el = field(), AX.setValue(el, query) else { throw PIMFailure("search_set") }
        try await verify("search_query") {
            guard let current = field(), CFEqual(el, current) else { return false }
            return AX.string(current, kAXValueAttribute) == query
        }
    }
}
