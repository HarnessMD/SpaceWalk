import AppKit
import JevCore

/// Apple events are optional. Never request permission during a command. On Macs without
/// preauthorization, use the accessible tab strip and tagged keys instead.
private struct Tabs: Sendable {
    let selected: Int
    let titles: [String]
    let hosts: [String]
    let scripted: Bool
    var count: Int { titles.count }

    /// Off the main thread, with a 2 s limit: a stuck browser cannot freeze the notch. Nil when it did not answer.
    static func script(_ app: AppIdentity, _ body: String, limit: Double = 2) async -> String? {
        guard ["com.apple.Safari", "com.google.Chrome"].contains(app.bundleId),
              Apps.frontmost().pid == app.pid, !Task.isCancelled else { return nil }
        let target = NSAppleEventDescriptor(bundleIdentifier: app.bundleId)
        guard AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, false) == noErr else { return nil }
        let modeCheck = app.bundleId == "com.google.Chrome" ? "if mode is not \"normal\" then return \"\"" : ""
        let source = """
        set sep to character id 31
        set rs to character id 30
        set AppleScript's text item delimiters to sep
        with timeout of 2 seconds
            tell application id "\(app.bundleId)"
                tell front window
                    \(modeCheck)
                    \(body)
                end tell
            end tell
        end timeout
        """
        guard var out = try? await OSAScript.run(source, limit: limit) else { return nil }
        if out.hasSuffix("\n") { out.removeLast() }
        return out
    }

    // Only use keyboard fallback when no event was attempted. A timeout could mean it already ran.
    static func navigate(_ app: AppIdentity, to url: URL) async throws -> Bool {
        let target = NSAppleEventDescriptor(bundleIdentifier: app.bundleId)
        guard AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, false) == noErr else { return false }
        let tab = app.bundleId == "com.apple.Safari" ? "current tab" : "active tab"
        guard await script(app, "set URL of \(tab) to \(OSAScript.literal(url.absoluteString))\nreturn true") == "true" else {
            throw WorkflowFailure("navigation", "Couldn’t verify the navigation request.")
        }
        return true
    }

    static func read(_ app: AppIdentity, limit: Double = 2) async -> Tabs? {
        let safari = app.bundleId == "com.apple.Safari"
        let body = safari ? "return ((index of current tab) as text) & rs & ((name of every tab) as text) & rs & ((URL of every tab) as text)"
                          : "return ((active tab index) as text) & rs & ((title of every tab) as text) & rs & ((URL of every tab) as text)"
        guard let out = await script(app, body, limit: limit) else { return nil }
        let parts = out.split(separator: "\u{1E}", omittingEmptySubsequences: false)
        guard parts.count == 3, let current = Int(parts[0]) else { return nil }
        let names = parts[1].split(separator: "\u{1F}", omittingEmptySubsequences: false).map(String.init)
        let urls = parts[2].split(separator: "\u{1F}", omittingEmptySubsequences: false).map(String.init)
        guard current > 0, current <= names.count, urls.count == names.count else { return nil }
        return Tabs(selected: current, titles: names, hosts: urls.map { URL(string: $0)?.host ?? "" }, scripted: true)
    }

    static func select(_ app: AppIdentity, _ n: Int) async -> Bool {
        let set = app.bundleId == "com.apple.Safari" ? "set current tab to tab \(n)" : "set active tab index to \(n)"
        return await script(app, set + "\nreturn true") == "true"
    }

    func index(for flow: BrowserEditWorkflow) throws -> Int {
        switch flow {
        case .cycle(let direction): return direction == .next ? selected % count + 1 : (selected + count - 2) % count + 1
        case .number(.last): return count
        case .number(.number(let n)) where (1...count).contains(n): return n
        case .title(let name):
            let exact = titles.indices.filter { titles[$0].localizedCaseInsensitiveCompare(name) == .orderedSame }
            let matches = exact.isEmpty ? titles.indices.filter {
                titles[$0].localizedCaseInsensitiveContains(name) || hosts[$0].localizedCaseInsensitiveContains(name)
            } : exact
            if matches.count == 1 { return matches[0] + 1 }
            if matches.count > 1 { throw WorkflowFailure("ambiguous", "More than one tab matches.") }
        default: break
        }
        throw WorkflowFailure("missing_tab", "No matching tab in this window.")
    }
}

extension BrowserEditTask {
    static func tabButtons(pid: pid_t) -> [AXUIElement] {
        guard let strip = AX.tabStrip(pid: pid) else { return [] }
        var tabs = [AXUIElement]()
        func collect(_ group: AXUIElement, depth: Int) {
            for el in AX.children(group) {
                let role = AX.string(el, kAXRoleAttribute)
                if role == kAXRadioButtonRole { tabs.append(el) }
                else if role == kAXTabGroupRole, depth < 3 { collect(el, depth: depth + 1) }
            }
        }
        collect(strip, depth: 0)
        return tabs
    }

    private func accessibleTabs() -> Tabs? {
        let buttons = Self.tabButtons(pid: pid)
        guard let i = buttons.firstIndex(where: { AX.bool($0, kAXValueAttribute) == true || AX.bool($0, kAXSelectedAttribute) == true }) else { return nil }
        let names = buttons.map { AX.string($0, kAXTitleAttribute) ?? AX.string($0, kAXDescriptionAttribute) ?? "" }
        return Tabs(selected: i + 1, titles: names, hosts: Array(repeating: "", count: names.count), scripted: false)
    }

    func tabs(_ flow: BrowserEditWorkflow) async throws {
        guard let before = await Tabs.read(app) ?? accessibleTabs() else {
            throw WorkflowFailure("tab_strip", "Couldn’t read the tabs in this window.")
        }
        try checkWindow()
        var expected = before.count, target: Int?, acknowledged = true
        switch flow {
        case .newTab:
            expected += 1
            try key(.character("t"))
        case .close:
            guard before.count > 1 else { throw WorkflowFailure("last_tab", "Closing the last tab would close the window.") }
            guard AX.bool(window, kAXEditedAttribute) != true,
                  AX.children(window).allSatisfy({ AX.string($0, kAXRoleAttribute) != kAXSheetRole }) else {
                throw WorkflowFailure("pending_edits", "This window has pending changes.")
            }
            expected -= 1
            try key(.character("w"))
        case .reopen:
            if let item = AX.menuItem(pid: pid, menu: "History", item: "Reopen Closed Tab"), AX.bool(item, kAXEnabledAttribute) == false {
                throw WorkflowFailure("history", "No closed tab to restore.")
            }
            expected += 1
            try key(.character("t"), [.command, .shift])
        default:
            let n = try before.index(for: flow)
            if n == before.selected { return }
            target = n
            if before.scripted {
                acknowledged = await Tabs.select(app, n)
            } else {
                let buttons = Self.tabButtons(pid: pid)
                guard buttons.count == before.count, AX.press(buttons[n - 1]) else {
                    throw WorkflowFailure("tab_switch", "Couldn’t select the tab.")
                }
            }
        }
        let readback = DestinationCheck { [self, expected, target] deadline in
            guard enabled(), Apps.frontmost().isSame(as: app), Mono.now() < deadline,
                  await InputFocus.acquire(app, prior: InputFocus(window: window, keyboard: nil),
                                           page: false, enabled: enabled) != nil,
                  (try? checkWindow()) != nil, Mono.now() < deadline else { return false }
            let after = before.scripted ? await Tabs.read(app, limit: min(2, deadline - Mono.now())) : accessibleTabs()
            guard let after, after.count == expected, (try? checkWindow()) != nil else { return false }
            if let target { return after.selected == target }
            if flow == .newTab { return after.selected != before.selected }
            if flow == .reopen { return !after.titles[after.selected - 1].isEmpty || !after.hosts[after.selected - 1].isEmpty }
            return true
        }
        let end = Mono.now() + 1.5
        while acknowledged && Mono.now() < end {
            try await Task.sleep(for: .milliseconds(45))
            do { try checkWindow() } catch is WorkflowFailure { break }
            let after = before.scripted ? await Tabs.read(app) : accessibleTabs()
            guard let after, after.count == expected else { continue }
            if let target, after.selected != target { continue }
            if flow == .newTab, after.selected == before.selected { continue }
            if flow == .reopen, after.titles[after.selected - 1].isEmpty && after.hosts[after.selected - 1].isEmpty { continue }
            return
        }
        throw UncheckedInput(destination: readback)
    }

    func visit(_ url: URL) async throws {
        guard let valid = BrowserEditWorkflow(id: "web.visit", slots: ["domain": url.absoluteString]),
              valid == .visit(url), let host = url.host else { throw WorkflowFailure("address", "Invalid web address.") }
        if try await !Tabs.navigate(app, to: url) {
            try key(.character("l"))
            try await verify("address_focus", "Couldn’t focus the address bar.") {
                guard let info = AX.focusedField(pid: pid) else { return false }
                return [info.label, info.placeholder].compactMap { $0 }.contains { $0.localizedCaseInsensitiveContains("address") }
            }
            guard let field = AX.focusedElement(pid: pid) else { throw WorkflowFailure("address_focus", "The address bar changed.") }
            try await insert(url.absoluteString, in: field, replace: true)
            guard focused(field) else { throw WorkflowFailure("address_focus", "The address bar changed.") }
            try key(.named(.return), [])
        }
        try await verify("host", "Couldn’t verify the destination.", timeout: 3) {
            guard let address = Browser.documentURL(pid: pid), let page = URL(string: address),
                  let destination = page.host?.lowercased() else { return false }
            return (destination == host.lowercased() || destination == "www." + host.lowercased())
                && (url.path.isEmpty || url.path == page.path) && (url.query == nil || url.query == page.query)
        }
    }
}

extension LiveElements: MailResolving {
    public func prefersGmail(on screen: Observation) async -> Bool {
        guard !screen.unavailable, !screen.blackedOut, screen.focusedField?.secure != true else { return false }
        if screen.app.bundleId == "com.google.Chrome", await Tabs.gmail(screen.app, select: false) { return true }
        // Never launch Mail or prompt for Automation access just to count accounts.
        let target = NSAppleEventDescriptor(bundleIdentifier: "com.apple.mail")
        guard Apps.running(bundleId: "com.apple.mail") != nil,
              AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, false) == noErr else {
            return screen.app.bundleId != "com.apple.mail"
        }
        let count = try? await OSAScript.run("tell application id \"com.apple.mail\" to return count of accounts")
        return count?.trimmingCharacters(in: .whitespacesAndNewlines) == "0"
    }
}

extension Tabs {
    // Return only a match flag. No titles, messages or tab URLs cross the script boundary.
    static func gmail(_ app: AppIdentity, select: Bool) async -> Bool {
        guard app.bundleId == "com.google.Chrome" else { return false }
        let line = select ? "set active tab index to i" : ""
        if let matched = await script(app, """
        repeat with i from 1 to count of tabs
            if URL of tab i starts with "https://mail.google.com/" then
                \(line)
                return true
            end if
        end repeat
        return false
        """) { return matched == "true" }
        // No Automation permission. Match only tab URLs, never a title supplied by a page.
        guard Apps.frontmost().pid == app.pid, !Task.isCancelled,
              let strip = AX.tabStrip(pid: app.pid),
              let tab = AX.find(in: strip, maxNodes: 150, maxDepth: 4, where: { el, role in
                  guard role == kAXRadioButtonRole, let raw = Browser.address(of: el),
                        let url = URL(string: raw) else { return false }
                  return url.scheme == "https" && url.host == "mail.google.com"
              }) else { return false }
        return !select || AX.press(tab)
    }
}

extension ComposeTask {
    func gmailTab() async throws -> Bool {
        try check()
        if Browser.isBrowser(app.bundleId), let web = Browser.webArea(pid: app.pid), rightSite(web) {
            page = web
            return true
        }
        guard await Tabs.gmail(app, select: true) else { return false }
        try await wait {
            try self.check()
            guard let web = Browser.webArea(pid: self.app.pid), self.rightSite(web) else { return false }
            self.page = web
            return true
        }
        return true
    }
}
