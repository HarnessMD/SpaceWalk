import AppKit
import JevCore

extension BrowserEditTask {
    /// Only controls inside this page qualify. Stop on a duplicate or an incomplete traversal.
    func control(_ label: String, role: String?) throws -> AXUIElement {
        guard let page = Browser.webArea(pid: pid) else {
            // Which part was missing, for the run log: the window, or a page inside it.
            let token = AX.focusedWindow(AX.app(pid)) == nil ? "page:no_window" : "page:no_web_area"
            throw WorkflowFailure(token, "No web page was available.")
        }
        let wanted = label.trimmingCharacters(in: .whitespacesAndNewlines)
        var queue = [page], i = 0, found: AXUIElement?
        let deadline = Mono.now() + 2
        while i < queue.count {
            guard i < 10000, Mono.now() < deadline, !Task.isCancelled else {
                throw WorkflowFailure("page_limit", "Couldn’t check the whole page for a unique match.")
            }
            let el = queue[i]
            i += 1
            let kind = AX.string(el, kAXRoleAttribute) ?? ""
            if kind == "AXWebArea" && i != 1 { continue }
            let editable = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(kind)
            if role.map({ $0 == kind }) ?? editable {
                guard AX.bool(el, kAXEnabledAttribute) != false, AX.string(el, kAXSubroleAttribute) != kAXSecureTextFieldSubrole else { continue }
                var names = [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute].compactMap { AX.string(el, $0) }
                if let title = AX.element(el, kAXTitleUIElementAttribute), let name = AX.string(title, kAXValueAttribute) { names.append(name) }
                if names.isEmpty && !editable {
                    names = AX.children(el).compactMap { AX.string($0, kAXValueAttribute) }
                }
                guard names.contains(where: { $0.localizedCaseInsensitiveCompare(wanted) == .orderedSame }),
                      !names.contains(where: { Config.isDenied(text: $0) }) else { continue }
                guard found == nil else { throw WorkflowFailure("ambiguous", "More than one control matches.") }
                found = el
            } else {
                queue.append(contentsOf: AX.children(el))
            }
        }
        guard let found else { throw WorkflowFailure("missing", "No matching control on this page.") }
        return found
    }

    func press(_ label: String, role: String) async throws {
        guard let page = Browser.webArea(pid: pid) else {
            throw WorkflowFailure("page:no_web_area", "No web page was available.")
        }
        let url = Browser.documentURL(pid: pid)
        let element = try control(label, role: role)
        if !AX.actions(element).contains(kAXPressAction) {
            // Some browsers expose actions only after focus. Never retry a posted press.
            guard await InputFocus.acquire(app, prior: InputFocus(window: window, keyboard: nil),
                                           enabled: enabled) != nil else {
                throw WorkflowFailure("focus_changed", "Couldn’t focus the target window.")
            }
        }
        let windows = AX.windowCount(pid: pid)
        let count = AX.tabStrip(pid: pid).map(AX.tabCount)
        let digest = role == kAXButtonRole ? Browser.pageTextDigest(pid: pid) : nil
        func state() -> [String?] {
            [kAXRoleAttribute, kAXValueAttribute, kAXExpandedAttribute, kAXSelectedAttribute, kAXTitleAttribute].map { AX.string(element, $0) }
        }
        let original = state()
        try checkWindow()
        guard InputFocus.canPressPage(window, app: app), Browser.webArea(pid: pid) == page,
              Browser.documentURL(pid: pid) == url, AX.bool(element, kAXEnabledAttribute) != false else {
            throw WorkflowFailure("focus_changed", "The front window or focus changed.")
        }
        let result = AXUIElementPerformAction(element, kAXPressAction as CFString)
        guard result == .success || result == .cannotComplete else {
            throw WorkflowFailure("press", "The control didn’t accept the press.")
        }
        do {
            try await verify("press_check", "Couldn’t verify the page change.", timeout: 2) {
                if let address = Browser.documentURL(pid: pid), address != url { return true }
                if let digest, Browser.webArea(pid: pid) != nil, state() != original || Browser.pageTextDigest(pid: pid) != digest { return true }
                if let count, let strip = AX.tabStrip(pid: pid), AX.tabCount(strip: strip) > count { return true }
                return AX.windowCount(pid: pid) > windows
            }
        } catch is WorkflowFailure {
            throw UncheckedInput()
        }
    }

    func find(_ query: String) async throws {
        try key(.character("f"))
        // A delayed shortcut must never put the query into a page's own form.
        func findField() -> AXUIElement? {
            guard let field = AX.focusedElement(pid: pid), focused(field),
                  AX.find(in: window, maxNodes: 1500, skipInto: ["AXWebArea"], where: { el, _ in CFEqual(el, field) }) != nil else { return nil }
            let names = [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute].compactMap { AX.string(field, $0) }
            guard names.contains(where: { $0.localizedCaseInsensitiveContains("find") }) ||
                  AX.string(field, kAXSubroleAttribute) == kAXSearchFieldSubrole else { return nil }
            return field
        }
        try await verify("find_field", "Couldn’t locate the browser’s Find field.") { findField() != nil }
        guard let field = findField() else { throw WorkflowFailure("find_field", "The Find field changed.") }
        try await insert(query, in: field, replace: true)
        // Not every browser exposes the count. Respect an explicit "0 of 0" when it does.
        try await Task.sleep(for: .milliseconds(100))
        try checkWindow()
        if let panel = AX.element(field, kAXParentAttribute), AX.find(in: panel, maxNodes: 50, maxDepth: 3, where: { el, role in
            guard role == kAXStaticTextRole, let count = AX.string(el, kAXValueAttribute) else { return false }
            return ["0/0", "0 of 0", "0 matches", "no matches", "not found"].contains(count.lowercased())
        }) != nil { throw WorkflowFailure("no_matches", "No matches on this page.") }
    }

    func navigate(_ flow: BrowserEditWorkflow) async throws {
        let command = flow == .reload ? "r" : flow == .back ? "[" : "]"
        if flow != .reload, let item = AX.menuItem(pid: pid, menu: "History", item: flow == .back ? "Back" : "Forward"),
           AX.bool(item, kAXEnabledAttribute) == false {
            throw WorkflowFailure("history", "No page in that direction.")
        }
        let action: BrowserEvents.Action = flow == .reload ? .reload : flow == .back ? .back : .forward
        try await navigatePage(action) { try key(.character(command)) }
    }

    /// The browser can echo a new address before it replaces the old document.
    /// Once a write is attempted, only read the destination, even on timeout.
    func navigatePage(_ action: BrowserEvents.Action, keyboard: () async throws -> Void) async throws {
        let page = PageStart(element: Browser.webArea(pid: pid), address: Browser.documentURL(pid: pid))
        let before = try await browserState()
        let pinned: BrowserEvents?
        if let before, let command = before.command(action), command.utf8.count < 14000 {
            pinned = before
            // A missing reply is uncertain. Only readback may recover it.
            guard let reply = try? await browserState(command: command), before.matchesTab(action, after: reply) else {
                try Task.checkCancellation()
                throw pendingPage(page, action, pinned: before, loading: false)
            }
        } else {
            pinned = nil
            try await keyboard()
        }
        var loading = false
        do {
            try await verify("navigation", "Couldn’t verify navigation.", timeout: 3) {
                page.ready(action, pid: pid, loading: &loading)
            }
        } catch is WorkflowFailure {
            throw pendingPage(page, action, pinned: pinned, loading: loading)
        }
    }

    private func pendingPage(_ page: PageStart, _ action: BrowserEvents.Action,
                             pinned: BrowserEvents?, loading: Bool) -> UncheckedInput {
        UncheckedInput(destination: DestinationCheck { [self] deadline in
            var observed = loading
            guard Mono.now() < deadline, (try? checkWindow()) != nil,
                  page.ready(action, pid: pid, loading: &observed) else { return false }
            if let pinned {
                guard Mono.now() < deadline,
                      let now = try? await browserState(limit: min(2, deadline - Mono.now())),
                      pinned.matchesTab(action, after: now) else { return false }
            }
            return (try? checkWindow()) != nil
        })
    }

    func scroll(_ flow: BrowserEditWorkflow) async throws {
        guard let page = Browser.webArea(pid: pid), let frame = AX.frame(page), AX.focusedField(pid: pid) == nil else {
            throw WorkflowFailure("page_focus", "The page doesn’t have focus.")
        }
        let point = CGPoint(x: frame.center.x, y: frame.center.y)
        let before = AX.scrollPosition(window: window, at: point)
        // Chrome may expose no scrollbar. Use displacement of a fixed page node as evidence.
        let anchor = AX.find(in: page, maxNodes: 200) { el, role in
            [kAXStaticTextRole, "AXHeading", "AXLink"].contains(role) && AX.frame(el) != nil
        }
        let y = anchor.flatMap(AX.frame)?.y
        let up = flow == .scroll(.up) || flow == .edge(.top)
        let edge = flow == .edge(.top) || flow == .edge(.bottom)
        try key(.named(edge ? (up ? .home : .end) : (up ? .pageUp : .pageDown)), [])
        func moved() -> Bool {
            if let before, let after = AX.scrollPosition(window: window, at: point) {
                if edge { return up ? after <= 0.001 : after >= 0.999 }
                return up ? after < before || after <= 0.001 : after > before || after >= 0.999
            }
            guard let anchor, let y, let after = AX.frame(anchor)?.y else { return false }
            return up ? after > y : after < y
        }
        do {
            try await verify("scroll", "Scroll position unavailable.", moved)
        } catch is WorkflowFailure {
            throw UncheckedInput()
        }
    }
}

// Immutable reference retained only to compare the document before and after reload.
private struct PageStart: @unchecked Sendable {
    let element: AXUIElement?
    let address: String?

    func ready(_ action: BrowserEvents.Action, pid: pid_t, loading: inout Bool) -> Bool {
        guard let current = Browser.webArea(pid: pid) else {
            if element != nil { loading = true }
            return false
        }
        if AX.bool(current, "AXLoaded") == false || AX.bool(current, "AXBusy") == true {
            loading = true
            return false
        }
        guard let now = Browser.documentURL(pid: pid) else { return false }
        switch action {
        case .visit(let url):
            guard let host = url.host?.lowercased(), let page = URL(string: now),
                  let destination = page.host?.lowercased() else { return false }
            // A different page on the same host can still be visible during a root visit.
            if now == address && !loading && element.map({ CFEqual($0, current) }) == true {
                guard (page.path.isEmpty ? "/" : page.path) == (url.path.isEmpty ? "/" : url.path),
                      page.query == url.query, page.fragment == url.fragment else { return false }
            }
            return (destination == host || destination == "www." + host)
                && (url.path.isEmpty || url.path == page.path) && (url.query == nil || url.query == page.query)
        case .reload: return loading || element.map { !CFEqual($0, current) } == true
        case .back, .forward: return now != address
        default: return false
        }
    }
}
