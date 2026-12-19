import AppKit
import JevCore

/// One operation owned by the gated runner. No clipboard, page scripts, model-selected
/// buttons, synthetic Return, retry, or automatic send when streaming ends early.
@WritingActor
final class ComposeTask {
    let plan: ComposeRequest
    var deadline: Double
    let enabled: @Sendable () -> Bool
    var privateOrigin = false
    var app: AppIdentity
    var window: AXUIElement?
    var editor: AXUIElement?
    var page: AXUIElement?
    var address: String?
    var expected = ""
    var caret = NSRange()
    var mailID: Int?
    var replyRow: AXUIElement?
    var wrote = false
    var focused = false

    init(_ plan: ComposeRequest, app: AppIdentity, enabled: @escaping @Sendable () -> Bool) {
        self.plan = plan
        self.app = app
        self.enabled = enabled
        deadline = Mono.now() + (plan.target == "Gmail" && plan.opensMail ? 5 : 4)
    }

    static func perform(_ plan: ComposeRequest, screen: Observation, writer: ComposeWriter?,
                        enabled: @escaping @Sendable () -> Bool) async throws {
        guard plan.canStart(on: screen) else {
            if screen.unavailable { throw WritingError.protect("unavailable") }
            if plan.target.isEmpty { throw WritingError.protect("no_target") }
            if screen.blackedOut { throw WritingError.protect("blackout") }
            if screen.focusedField?.secure == true { throw WritingError.protect("secure_field") }
            if screen.elements.contains(where: \.secure) { throw WritingError.protect("secure_element") }
            if screen.offscreen.contains(where: \.secure) { throw WritingError.protect("secure_offscreen") }
            if screen.withheld.contains(where: \.secure) { throw WritingError.protect("secure_withheld") }
            throw WritingError.protect("blocked_app")
        }
        guard screen.app.isSame(as: Apps.frontmost()) else { throw WritingError.protect("front_changed") }
        let job = ComposeTask(plan, app: screen.app, enabled: enabled)
        job.privateOrigin = plan.opensMail && (screen.unavailable || screen.localOnly ||
            ContextStore.blocked(screen.app.bundleId) || AX.focusedWindow(AX.app(screen.app.pid)) == nil)
        try job.checkStart()
        if let person = plan.recipient {
            let spoken = person.replacingOccurrences(of: #"(?i)\s+at\s+"#, with: "@", options: .regularExpression)
                .replacingOccurrences(of: #"(?i)\s+dot\s+"#, with: ".", options: .regularExpression)
            job.address = try PIMTask.recipient(spoken)
        }
        guard !(plan.forward && job.address == nil),
              !(plan.send && plan.mail && !plan.reply && job.address == nil),
              !(plan.send && plan.literal == nil && plan.instruction == nil) else {
            throw PIMFailure("incomplete", "Give a recipient and message before sending or forwarding.")
        }
        var selection: String?
        if plan.selection {
            try job.bindFocused()
            guard let field = job.editor, let value = AX.string(field, kAXSelectedTextAttribute),
                  !value.isEmpty, let range = Range(job.caret, in: job.expected),
                  String(job.expected[range]) == value else { throw PIMFailure("selection", "Select editable text first.") }
            selection = value
        }
        try job.checkStart()
        var replyText: String?
        if plan.needsReplyText {
            if plan.id == "mail.respond" {
                replyText = try await job.selectedMail()
                try await job.prepare() // verify the selection again before the provider sees it
            } else {
                try await job.prepare()
                replyText = try job.selectedBubble()
            }
            try job.check()
        }
        // No writer can start while a private origin is still in front.
        let gmail = plan.target == "Gmail" && plan.id != "gmail.send"
        let prepareFirst = job.privateOrigin || gmail
        if prepareFirst {
            do { try await job.prepare() }
            catch WritingError.limit { throw PIMFailure("mail_load", "The mail editor wasn’t ready in time.") }
            // The site, headers and editor are now checked. The provider and
            // insertion share a fresh four seconds, including the final check.
            job.deadline = Mono.now() + 4
        }
        try await Composition.run(plan, writer: writer, selection: selection, replyText: replyText, deadline: job.deadline,
                                  prepare: { if !prepareFirst && !plan.needsReplyText { try await job.prepare() } },
                                  insert: { try await job.insert($0) },
                                  finish: { try await job.finish() })
    }

    // Only before opening a fixed destination. No fields, window titles or tab list
    // are read on a protected origin. The destination always goes through check().
    func checkStart() throws {
        if !privateOrigin { return try check() }
        try Task.checkCancellation()
        guard enabled(), !Apps.keyboardIsOurs, app.isSame(as: Apps.frontmost()),
              Mono.now() < deadline else { throw WritingError.interrupted }
    }

    func check() throws {
        try Task.checkCancellation()
        guard Mono.now() < deadline else { throw WritingError.limit }
        guard enabled(), !Apps.keyboardIsOurs, app.isSame(as: Apps.frontmost()),
              let current = AX.focusedWindow(AX.app(app.pid)),
              window.map({ CFEqual($0, current) }) ?? true,
              AX.focusedField(pid: app.pid)?.secure != true else { throw WritingError.interrupted }
        let browser = Browser.isBrowser(app.bundleId)
        let listed = browser ? ScreenCapture.titles(pid: app.pid, at: AX.frame(current)) : []
        guard (!Config.denyApps.contains(app.bundleId) || plan.matchesPrivateDestination(in: app.bundleId)) else { throw WritingError.protect("blocked_app") }
        guard !Blackout().covers(app: app, title: AX.string(current, kAXTitleAttribute), listed: listed,
                                 english: browser && Browser.isEnglish(app.bundleId, pid: app.pid)) else { throw WritingError.protect("blackout") }
        if let replyRow {
            guard AX.bool(replyRow, kAXSelectedAttribute) == true,
                  AX.element(replyRow, kAXWindowAttribute).map({ CFEqual($0, current) }) == true else {
                throw WritingError.interrupted
            }
        }
        if let page {
            guard let now = Browser.webArea(pid: app.pid), CFEqual(now, page), rightSite(now) else { throw WritingError.interrupted }
        }
        try Task.checkCancellation()
        guard Mono.now() < deadline else { throw WritingError.limit }
    }

    func rightSite(_ web: AXUIElement) -> Bool {
        guard let raw = Browser.address(of: web), let url = URL(string: raw), url.scheme == "https",
              let host = url.host?.lowercased() else { return false }
        switch plan.target {
        case "Gmail": return host == "mail.google.com"
        case "Outlook": return ["outlook.office.com", "outlook.live.com", "outlook.office365.com"].contains(host)
        case "Google Docs": return host == "docs.google.com" && url.path.hasPrefix("/document/")
        default: return true
        }
    }

    func wait(_ ready: () throws -> Bool) async throws {
        while Mono.now() < deadline {
            try Task.checkCancellation()
            guard enabled() else { throw WritingError.interrupted }
            if try ready() { return }
            try await Task.sleep(for: .milliseconds(35))
        }
        throw WritingError.limit
    }

    func activate(_ bundle: String) async throws {
        if app.bundleId != bundle {
            guard await Apps.activate(bundleId: bundle, name: "") else { throw PIMFailure("launch", "Couldn’t open the requested app.") }
            try await wait { Apps.frontmost().bundleId == bundle }
            app = Apps.frontmost()
        }
        try check()
    }

    func prepare() async throws {
        try checkStart()
        switch plan.target {
        case "Gmail", "Outlook": try await webMail()
        case "Mail": try await appleMail()
        case "Notes":
            try await activate("com.apple.Notes")
            let task = PIMTask(workflow: .newNote(""), origin: app, enabled: enabled)
            try await task.notes()
            try await wait { try self.bindBody() }
        case "Slack", "Messages":
            let bundle = plan.target == "Slack" ? "com.tinyspeck.slackmacgap" : "com.apple.MobileSMS"
            guard !plan.send || app.bundleId == bundle else {
                throw PIMFailure("conversation", "Open the conversation before requesting a send.")
            }
            try await activate(bundle)
            try bindFocused()
            guard let editor, expected.isEmpty, !names(editor).contains(where: { $0.contains("search") }),
                  names(editor).contains(where: { $0.contains("message") || $0.contains("reply") || $0.contains("imessage") }) else {
                throw PIMFailure("conversation", "Open the conversation and put the cursor in its empty message box.")
            }
        case "Google Docs":
            guard let web = Browser.webArea(pid: app.pid), rightSite(web) else { throw PIMFailure("document", "Open the Google document first.") }
            page = web
            try bindFocused()
        default:
            if editor == nil {
                if let label = plan.field, !["this", "the", "current"].contains(label.lowercased()) {
                    let task = try BrowserEditTask(.fill(label: label, text: ""), on: observation(), enabled: enabled)
                    try bind(task.control(label, role: nil), requireFocus: false)
                } else { try bindFocused() }
            }
        }
        try check()
    }

    private func observation() -> Observation {
        Observation(snapshotId: "", takenAt: Mono.now(), app: app, focusedField: AX.focusedField(pid: app.pid),
                    elements: [], truncated: false, tookMs: 0)
    }

    func names(_ el: AXUIElement) -> [String] {
        [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute]
            .compactMap { AX.string(el, $0)?.lowercased() }
    }

    func bindFocused() throws {
        try check()
        guard let field = AX.focusedElement(pid: app.pid), let info = AX.focusedField(pid: app.pid),
              !info.secure else { throw PIMFailure("editor", "Put the cursor in an editable field.") }
        try bind(field, requireFocus: true)
    }

    func bind(_ field: AXUIElement, requireFocus: Bool) throws {
        guard AX.string(field, kAXSubroleAttribute) != kAXSecureTextFieldSubrole,
              AX.bool(field, kAXEnabledAttribute) != false, AX.bool(field, "AXEditable") != false,
              !names(field).contains(where: { Config.isDenied(text: $0) || $0.contains("password") }),
              let value = AX.string(field, kAXValueAttribute),
              let win = AX.focusedWindow(AX.app(app.pid)) else { throw WritingError.protect("editor") }
        if let range = AX.selectedRange(field), requireFocus {
            caret = NSRange(location: range.location, length: range.length)
        } else if !value.isEmpty && !plan.reply && !plan.forward {
            throw PIMFailure("caret", "Couldn’t verify the insertion point.")
        }
        expected = value
        window = win
        editor = field
        focused = requireFocus
    }

    func insert(_ text: String) async throws {
        try check()
        guard let editor, let range = Range(caret, in: expected), AX.string(editor, kAXValueAttribute) == expected,
              !focused || AX.focusedElement(pid: app.pid).map({ CFEqual(editor, $0) }) == true,
              !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && $0 != "\n" && $0 != "\t" }) else {
            throw WritingError.interrupted
        }
        let next = expected.replacingCharacters(in: range, with: text)
        if focused {
            // Some editors expose the new value before the insertion point.
            // Wait only for the expected caret, never retarget or replay text.
            let until = min(deadline, Mono.now() + 0.20)
            while true {
                try check()
                guard AX.focusedElement(pid: app.pid) == editor,
                      AX.string(editor, kAXValueAttribute) == expected else { throw WritingError.interrupted }
                if let selected = AX.selectedRange(editor), selected.location == caret.location,
                   selected.length == caret.length { break }
                guard wrote, Mono.now() < until else {
                    throw PIMFailure("caret", "The insertion point changed. Writing stopped.")
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            if AX.isSettable(editor, kAXSelectedTextAttribute) {
                guard AXUIElementSetAttributeValue(editor, kAXSelectedTextAttribute as CFString, text as CFString) == .success else { throw WritingError.interrupted }
            } else {
                // Use the existing insertion path only while the exact focused editor is pinned.
                let pid = app.pid, identity = CFHash(editor), until = deadline, live = enabled
                let task = try BrowserEditTask(.dictate(text), on: observation(), enabled: {
                    live() && Mono.now() < until && AX.focusedElement(pid: pid).map { CFHash($0) } == identity
                })
                try await task.edit(.dictate(text))
            }
        } else {
            guard AX.setValue(editor, next) else { throw WritingError.interrupted }
        }
        try await wait { AX.string(editor, kAXValueAttribute) == next }
        expected = next
        caret = NSRange(location: caret.location + text.utf16.count, length: 0)
        wrote = true
    }
}
