import AppKit
import JevCore

/// Only onboarding can ask. A task never starts a browser to obtain permission.
public enum BrowserAutomation {
    static let chrome = "com.google.Chrome", safari = "com.apple.Safari"

    static let setupKey = "browserAndAppearanceAutomationSetupShown"
    static let systemEvents = "com.apple.systemevents"
    static func allowed(_ id: String) -> Bool { permission(id, ask: false) }

    /// System Events quits when idle, and macOS can't tell whether it is allowed while it isn't running.
    static func startSystemEvents() async {
        guard Apps.running(bundleId: systemEvents) == nil,
              let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: systemEvents) else { return }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: config)
    }

    private static func permission(_ id: String, ask: Bool) -> Bool {
        guard [chrome, safari, systemEvents].contains(id), Apps.running(bundleId: id) != nil else { return false }
        let target = NSAppleEventDescriptor(bundleIdentifier: id)
        return AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, ask) == noErr
    }

    /// Runs before the panel, microphone and shortcuts, including the first launch after upgrade.
    @MainActor public static func setup() async {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: setupKey) else { return }
        let installed = [chrome, safari, systemEvents].filter { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil }
        guard !installed.isEmpty else { return }
        let missing = await Task.detached { installed.filter { !allowed($0) } }.value
        defaults.set(true, forKey: setupKey)
        guard !missing.isEmpty else { return }

        var reasons = [String]()
        let browsers = missing.filter { $0 != systemEvents }.map { $0 == chrome ? "Chrome" : "Safari" }
        if !browsers.isEmpty {
            reasons.append("Open " + browsers.joined(separator: " and ") + " before choosing Allow to let SpaceWalk read tab titles and addresses, switch tabs, and open or close pages.")
        }
        if missing.contains(systemEvents) {
            reasons.append("SpaceWalk uses System Events to change dark mode.")
        }
        let alert = NSAlert()
        alert.messageText = "Allow SpaceWalk to use Automation?"
        alert.informativeText = reasons.joined(separator: " ") + " macOS may ask once per app. You can skip this and keep using Accessibility."
        alert.addButton(withTitle: "Allow")
        alert.addButton(withTitle: "Not Now")
        NSApplication.shared.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        for id in missing {
            if id == systemEvents { await startSystemEvents() }
            _ = await Task.detached { permission(id, ask: true) }.value
        }
    }
}

/// Ephemeral, local only. Chrome exposes tab IDs. Safari exposes only positions,
/// so require a unique URL at the same position before targeting a Safari tab.
struct BrowserEvents: Sendable {
    let chrome: Bool
    let windowID: Int
    let selected: Int
    let titles: [String]
    let urls: [String]
    let ids: [String]
    var address: String { urls[selected - 1] }

    enum Action: Sendable {
        case select(Int), open, close, visit(URL), back, forward, reload
    }

    init?(_ reply: String, chrome: Bool, separator: String) {
        let parts = reply.components(separatedBy: separator)
        guard parts.count >= 6, let window = Int(parts[0]), let index = Int(parts[1]),
              let n = Int(parts[2]), (1...500).contains(n), (1...n).contains(index),
              parts.count == 3 + 3 * n else { return nil }
        self.chrome = chrome
        windowID = window
        selected = index
        titles = Array(parts[3..<(3+n)])
        urls = Array(parts[(3+n)..<(3+2*n)])
        ids = Array(parts.suffix(n))
        guard chrome || ids == urls else { return nil }
        if chrome && (ids.contains(where: { Int($0) == nil }) || Set(ids).count != n) { return nil }
    }

    func unique(_ n: Int) -> Bool {
        guard (1...ids.count).contains(n) else { return false }
        let id = ids[n - 1]
        return !id.isEmpty && id != "missing value" && ids.filter { $0 == id }.count == 1
    }

    func command(_ action: Action) -> String? {
        guard unique(selected) else { return nil }
        let tab = chrome ? "active tab" : "current tab"
        func pin(_ i: Int) -> String {
            let key = chrome ? "id" : "URL"
            return "if (\(key) of tab \(i) as text) is not \(OSAScript.literal(ids[i - 1])) then return \"stale\""
        }
        let selection = chrome ? "active tab index" : "index of current tab"
        let write: String
        switch action {
        case .select(let n):
            guard unique(n) else { return nil }
            write = pin(n) + "\n" + (chrome ? "set active tab index to \(n)" : "set current tab to tab \(n)")
        case .open:
            write = chrome ? "make new tab at end of tabs" :
                "set newPage to make new tab at end of tabs\nset current tab to newPage"
        case .close:
            guard ids.count > 1 else { return nil }
            write = chrome ? "close tab id \(OSAScript.literal(ids[selected - 1]))" : "close tab \(selected)"
        case .visit(let url):
            guard ["http","https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else { return nil }
            write = "set URL of \(tab) to \(OSAScript.literal(url.absoluteString))"
        case .back, .forward, .reload:
            guard chrome else { return nil }
            let verb = switch action { case .back: "go back"; case .forward: "go forward"; default: "reload" }
            write = verb + " active tab"
        }
        return """
        if (id as text) is not "\(windowID)" then return "stale"
        if (count of tabs) is not \(ids.count) then return "stale"
        if (\(selection)) is not \(selected) then return "stale"
        considering case
            \(pin(selected))
            \(write)
        end considering
        """
    }

    func matchesTab(_ action: Action, after: Self) -> Bool {
        guard after.windowID == windowID, after.chrome == chrome else { return false }
        switch action {
        case .select(let n):
            return after.selected == n && after.ids == ids
        case .open:
            var remaining = after.ids
            let added = remaining.remove(at: after.selected - 1)
            return !ids.contains(added) && remaining == ids
        case .close:
            var remaining = ids
            remaining.remove(at: selected - 1)
            return after.ids == remaining && after.unique(after.selected)
        case .visit, .back, .forward, .reload:
            // This reply pins the tab only. Page.swift checks the loaded document.
            return after.selected == selected && after.ids.count == ids.count && (!chrome || after.ids == ids)
        }
    }

    // The delimiter is new for every read. Page titles cannot supply field boundaries.
    static func source(_ bundle: String, separator: String, command: String) -> String {
        let chrome = bundle == BrowserAutomation.chrome
        let index = chrome ? "active tab index" : "index of current tab"
        let names = chrome ? "title" : "name"
        let keys = chrome ? "id" : "URL"
        return """
        set sep to "\(separator)"
        set AppleScript's text item delimiters to sep
        with timeout of 2 seconds
            tell application id "\(bundle)"
                if not frontmost then return "stale"
                tell front window
                    \(chrome ? "if mode is not \"normal\" then return \"private\"" : "")
                    \(command)
                end tell
                if not frontmost then return "stale"
                tell front window
                    \(chrome ? "if mode is not \"normal\" then return \"private\"" : "")
                    set wid to id as text
                    set sel to (\(index)) as text
                    set total to (count of tabs) as text
                    set labelsList to (\(names) of every tab) as text
                    set urlList to (URL of every tab) as text
                    set keyList to (\(keys) of every tab) as text
                    if (id as text) is not wid then return "stale"
                    if ((\(index)) as text) is not sel then return "stale"
                    return wid & sep & sel & sep & total & sep & labelsList & sep & urlList & sep & keyList
                end tell
            end tell
        end timeout
        """
    }
}

extension BrowserEditTask {
    func browserState(command: String = "", limit: Double = 2) async throws -> BrowserEvents? {
        try checkWindow()
        guard BrowserAutomation.allowed(app.bundleId) else { return nil }
        let sep = UUID().uuidString
        let source = BrowserEvents.source(app.bundleId, separator: sep, command: command)
        guard source.utf8.count <= 16384 else { return nil }
        try checkWindow()
        guard var reply = try? await OSAScript.run(source, limit: limit, check: checkWindow) else { return nil }
        try checkWindow()
        if reply.hasSuffix("\n") { reply.removeLast() }
        guard reply != "private", reply != "stale" else {
            throw WorkflowFailure("browser_changed", "The browser window is private or changed.")
        }
        return BrowserEvents(reply, chrome: app.bundleId == BrowserAutomation.chrome, separator: sep)
    }

    /// False means no write was attempted. Never fall back after a timeout.
    func sendBrowser(_ action: BrowserEvents.Action, from before: BrowserEvents) async throws -> Bool {
        guard let command = before.command(action), command.utf8.count < 14000 else { return false }
        try checkWindow()
        if let after = try? await browserState(command: command), before.matchesTab(action, after: after) { return true }
        throw UncheckedInput(destination: DestinationCheck { [self] deadline in
            guard Mono.now() < deadline, let state = try? await browserState(limit: min(2, deadline - Mono.now())) else { return false }
            return before.matchesTab(action, after: state)
        })
    }
}
