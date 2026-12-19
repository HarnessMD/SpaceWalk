import AppKit
import JevCore

/// The input was posted, but its result can't be read. Never retry it as a failed dispatch.
struct UncheckedInput: Error {
    var destination: DestinationCheck? = nil
}

struct WorkflowFailure: Error {
    let token: String
    let detail: String
    init(_ token: String, _ detail: String) { self.token = token; self.detail = detail }
}

/// One front window, one action, bounded readback. A timeout never causes a second dispatch.
// As in InputFocus, the retained AX window handle is immutable.
struct BrowserEditTask: @unchecked Sendable {
    let app: AppIdentity
    let window: AXUIElement
    let enabled: @Sendable () -> Bool
    var pid: pid_t { app.pid }

    init(_ flow: BrowserEditWorkflow, on screen: Observation, enabled: @escaping @Sendable () -> Bool) throws {
        app = screen.app
        self.enabled = enabled
        guard flow.supports(screen.app), !screen.blackedOut, !screen.unavailable, !Config.denyApps.contains(screen.app.bundleId),
              screen.focusedField?.secure != true, screen.app.pid > 0,
              let front = AX.focusedWindow(AX.app(screen.app.pid)) else {
            throw WorkflowFailure("protected", "This window is unavailable or protected.")
        }
        window = front
        try checkWindow()
    }

    func checkWindow() throws {
        try Task.checkCancellation()
        guard enabled(), InputFocus.isKey(window, pid: pid),
              !Blackout().covers(bundleId: app.bundleId, title: AX.string(window, kAXTitleAttribute)),
              AX.focusedField(pid: pid)?.secure != true else {
            throw WorkflowFailure("focus_changed", "The front window or focus changed.")
        }
    }

    func key(_ key: Key, _ flags: Modifiers = .command) throws {
        try checkWindow()
        let down = try CGEventFactory.make(.keyDown(key, modifiers: flags))
        let up = try CGEventFactory.make(.keyUp(key, modifiers: flags))
        down.postToPid(pid)
        up.postToPid(pid)
    }

    func verify(_ token: String, _ message: String, timeout: Double = 1, _ condition: () -> Bool) async throws {
        let end = Mono.now() + timeout
        repeat {
            try checkWindow()
            if condition() { return }
            try await Task.sleep(for: .milliseconds(40))
        } while Mono.now() < end
        throw WorkflowFailure(token, message)
    }

    func perform(_ flow: BrowserEditWorkflow) async throws -> VerificationEvidence {
        switch flow {
        case .newTab, .close, .reopen, .title, .number, .cycle:
            try await tabs(flow)
        case .visit(let url):
            try await visit(url)
            return .url
        case .copyURL:
            let browser = try await browserState()
            guard let url = browser?.address ?? Browser.documentURL(pid: pid) ?? Browser.currentURL(pid: pid),
                  URL(string: url)?.host != nil else { throw WorkflowFailure("address", "No page address was available.") }
            try checkWindow()
            let board = NSPasteboard.general
            board.clearContents()
            guard board.setString(url, forType: .string), board.string(forType: .string) == url else {
                throw WorkflowFailure("clipboard", "The address didn’t copy.")
            }
            return .url
        case .back, .forward, .reload:
            try await navigate(flow)
        case .scroll, .edge:
            try await scroll(flow)
        case .link(let label), .button(let label):
            try await press(label, role: flow == .link(label) ? "AXLink" : kAXButtonRole)
        case .fill(let label, let text):
            let field = try control(label, role: nil)
            try checkWindow()
            guard AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success else {
                throw WorkflowFailure("focus", "The field wouldn’t take focus.")
            }
            try await verify("focus", "The field didn’t receive focus.") { focused(field) }
            try await insert(text, in: field, replace: true)
            return .fieldValue
        case .find(let query):
            try await find(query)
            return .fieldValue
        case .copy:
            try await copy()
        case .type, .dictate, .paste, .undo, .selectAll:
            try await edit(flow)
            return .fieldValue
        }
        return .snapshotDiff
    }
}
