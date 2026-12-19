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
            guard i < 2500, Mono.now() < deadline, !Task.isCancelled else {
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
        let element = try control(label, role: role)
        let url = Browser.documentURL(pid: pid), windows = AX.windowCount(pid: pid)
        let count = AX.tabStrip(pid: pid).map(AX.tabCount)
        let digest = role == kAXButtonRole ? Browser.pageTextDigest(pid: pid) : nil
        func state() -> [String?] {
            [kAXRoleAttribute, kAXValueAttribute, kAXExpandedAttribute, kAXSelectedAttribute, kAXTitleAttribute].map { AX.string(element, $0) }
        }
        let original = state()
        try checkWindow()
        guard AX.press(element) else { throw WorkflowFailure("press", "The control didn’t accept the press.") }
        try await verify("press_check", "Couldn’t verify the page change.", timeout: 2) {
            if let address = Browser.documentURL(pid: pid), address != url { return true }
            if let digest, Browser.webArea(pid: pid) != nil, state() != original || Browser.pageTextDigest(pid: pid) != digest { return true }
            if let count, let strip = AX.tabStrip(pid: pid), AX.tabCount(strip: strip) > count { return true }
            return AX.windowCount(pid: pid) > windows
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
        let page = Browser.webArea(pid: pid), url = Browser.documentURL(pid: pid)
        let command = flow == .reload ? "r" : flow == .back ? "[" : "]"
        if flow != .reload, let item = AX.menuItem(pid: pid, menu: "History", item: flow == .back ? "Back" : "Forward"),
           AX.bool(item, kAXEnabledAttribute) == false {
            throw WorkflowFailure("history", "No page in that direction.")
        }
        try key(.character(command))
        var loading = false
        try await verify("navigation", "Couldn’t verify navigation.", timeout: 3) {
            guard let current = Browser.webArea(pid: pid) else { loading = page != nil; return false }
            if AX.bool(current, "AXLoaded") == false || AX.bool(current, "AXBusy") == true { loading = true; return false }
            guard let now = Browser.address(of: current) else { return false }
            if flow == .reload { return loading || page.map { !CFEqual($0, current) } == true }
            return now != url
        }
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
