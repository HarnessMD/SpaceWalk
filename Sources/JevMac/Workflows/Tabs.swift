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

    @MainActor static func script(_ app: AppIdentity, _ body: String) -> NSAppleEventDescriptor? {
        guard ["com.apple.Safari", "com.google.Chrome"].contains(app.bundleId),
              Apps.frontmost().pid == app.pid, !Task.isCancelled else { return nil }
        let target = NSAppleEventDescriptor(bundleIdentifier: app.bundleId)
        guard AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, false) == noErr else { return nil }
        let modeCheck = app.bundleId == "com.google.Chrome" ? "if mode is not \"normal\" then return" : ""
        let source = """
        with timeout of 2 seconds
            tell application id "\(app.bundleId)"
                tell front window
                    \(modeCheck)
                    \(body)
                end tell
            end tell
        end timeout
        """
        var error: NSDictionary?
        let value = NSAppleScript(source: source)?.executeAndReturnError(&error)
        return error == nil ? value : nil
    }

    // Only use keyboard fallback when no event was attempted. A timeout could mean it already ran.
    @MainActor static func navigate(_ app: AppIdentity, to url: URL) throws -> Bool {
        let target = NSAppleEventDescriptor(bundleIdentifier: app.bundleId)
        guard AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, false) == noErr else { return false }
        let encoded = url.absoluteString.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let tab = app.bundleId == "com.apple.Safari" ? "current tab" : "active tab"
        guard script(app, "set URL of \(tab) to \"\(encoded)\"\nreturn true")?.booleanValue == true else {
            throw WorkflowFailure("navigation", "Couldn’t verify the navigation request.")
        }
        return true
    }

    @MainActor static func read(_ app: AppIdentity) -> Tabs? {
        let safari = app.bundleId == "com.apple.Safari"
        let body = safari ? "return {index of current tab, name of every tab, URL of every tab}"
                          : "return {active tab index, title of every tab, URL of every tab}"
        guard let values = script(app, body), let current = values.atIndex(1)?.int32Value,
              let names = values.atIndex(2), let urls = values.atIndex(3),
              current > 0, current <= names.numberOfItems else { return nil }
        let indices = 1...names.numberOfItems
        return Tabs(selected: Int(current), titles: indices.map { names.atIndex($0)?.stringValue ?? "" },
                    hosts: indices.map { URL(string: urls.atIndex($0)?.stringValue ?? "")?.host ?? "" }, scripted: true)
    }

    @MainActor static func select(_ app: AppIdentity, _ n: Int) -> Bool {
        let set = app.bundleId == "com.apple.Safari" ? "set current tab to tab \(n)" : "set active tab index to \(n)"
        return script(app, set + "\nreturn true")?.booleanValue == true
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
    private func tabButtons() -> [AXUIElement] {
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
        let buttons = tabButtons()
        guard let i = buttons.firstIndex(where: { AX.bool($0, kAXValueAttribute) == true || AX.bool($0, kAXSelectedAttribute) == true }) else { return nil }
        let names = buttons.map { AX.string($0, kAXTitleAttribute) ?? AX.string($0, kAXDescriptionAttribute) ?? "" }
        return Tabs(selected: i + 1, titles: names, hosts: Array(repeating: "", count: names.count), scripted: false)
    }

    func tabs(_ flow: BrowserEditWorkflow) async throws {
        guard let before = await Tabs.read(app) ?? accessibleTabs() else {
            throw WorkflowFailure("tab_strip", "Couldn’t read the tabs in this window.")
        }
        try checkWindow()
        var expected = before.count, target: Int?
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
                guard await Tabs.select(app, n) else { throw WorkflowFailure("tab_switch", "Couldn’t select the tab.") }
            } else {
                let buttons = tabButtons()
                guard buttons.count == before.count, AX.press(buttons[n - 1]) else {
                    throw WorkflowFailure("tab_switch", "Couldn’t select the tab.")
                }
            }
        }
        let end = Mono.now() + 1.5
        repeat {
            try await Task.sleep(for: .milliseconds(45))
            try checkWindow()
            let after = before.scripted ? await Tabs.read(app) : accessibleTabs()
            guard let after, after.count == expected else { continue }
            if let target, after.selected != target || after.titles[target - 1] != before.titles[target - 1] { continue }
            if flow == .reopen, after.titles[after.selected - 1].isEmpty && after.hosts[after.selected - 1].isEmpty { continue }
            return
        } while Mono.now() < end
        throw WorkflowFailure("tab_check", "Couldn’t verify the tab change.")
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
