import AppKit
import JevCore

extension SystemTask {
    private func open(_ address: String, bundle: String) async throws {
        guard let url = URL(string: address), let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle),
              await Apps.open(url: url, inAppAt: appURL) else { throw SystemFailure("url", "The requested app couldn’t open.") }
        try await wait("launch", "The requested app didn’t come forward.", seconds: 3) { Apps.frontmost().bundleId == bundle }
    }

    private func searchField(_ pid: pid_t) -> AXUIElement? {
        guard let field = AX.focusedElement(pid: pid), AX.focusedField(pid: pid)?.secure == false else { return nil }
        let attrs = [kAXSubroleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute, kAXTitleAttribute, kAXIdentifierAttribute]
        let text = attrs.compactMap { AX.string(field, $0)?.lowercased() }.joined(separator: " ")
        return ["search", "jump to", "spotlight", "quick switcher"].contains(where: text.contains) ? field : nil
    }

    private func replace(_ text: String, pid: pid_t, field: AXUIElement) async throws {
        try check()
        let failure = SystemFailure("query", "I couldn’t replace the search text.")
        guard searchField(pid) == field else { throw failure }
        // Electron can expose a readable search box whose AXValue is read-only. Replace its entire
        // contents through tagged events only when selection and focus can both be confirmed.
        if !AX.setValue(field, text) {
            guard let before = AX.string(field, kAXValueAttribute) else { throw failure }
            if !before.isEmpty {
                try key(.character("a"), .command, pid: pid)
                try await wait("select_query", failure.detail) {
                    guard searchField(pid) == field, let range = AX.selectedRange(field) else { return false }
                    return range.location == 0 && range.length == before.utf16.count
                }
            }
            for chunk in text {
                try check(pid)
                guard AX.focusedElement(pid: pid) == field else { throw failure }
                let down = try CGEventFactory.make(.text(String(chunk)))
                let up = try CGEventFactory.textUp(String(chunk))
                down.postToPid(pid)
                up.postToPid(pid)
            }
        }
        try await wait("query_readback", "The search text wasn’t verified.") {
            searchField(pid) == field && AX.string(field, kAXValueAttribute) == text
        }
    }

    func slack(_ flow: SystemWorkflow) async throws {
        let bundle = "com.tinyspeck.slackmacgap"
        let target: String, search: Bool, channel: Bool
        switch flow {
        case .channel(let name): target = name; search = false; channel = true
        case .dm(let name): target = name; search = false; channel = false
        case .search(let text): target = text; search = true; channel = false
        default: throw SystemFailure("intent", "Unknown Slack request.")
        }
        if Apps.frontmost().bundleId != bundle { try await open("slack://open", bundle: bundle) }
        let pid = Apps.frontmost().pid
        guard Apps.frontmost().bundleId == bundle else { throw SystemFailure("slack", "Slack isn’t in front.") }
        let previous = AX.focusedElement(pid: pid)
        try key(.character(search ? "g" : "k"), .command, pid: pid)
        let failure = SystemFailure("slack_field", "Slack’s search field didn’t open.")
        try await wait("slack_search", failure.detail) { searchField(pid) != nil && searchField(pid) != previous }
        guard let field = searchField(pid) else { throw failure }
        try check(pid)
        let query = search ? target : (channel ? "#" : "@") + target
        try await replace(query, pid: pid, field: field)
        if search {
            guard searchField(pid) == field, AX.string(field, kAXValueAttribute) == query else { throw failure }
            try key(.named(.return), [], pid: pid)
            try await wait("results", "I couldn’t verify Slack’s search results.", seconds: 3) {
                guard let window = AX.focusedWindow(AX.app(pid)), searchField(pid) != field else { return false }
                return AX.find(in: window) { el, role in
                    ["AXHeading", kAXButtonRole, kAXStaticTextRole].contains(role) &&
                        label(el).localizedCaseInsensitiveContains(target) && label(el).localizedCaseInsensitiveContains("search")
                } != nil
            }
            return
        }
        func matches(_ el: AXUIElement) -> Bool {
            let value = label(el).trimmingCharacters(in: CharacterSet(charactersIn: "#@ "))
            return value.localizedCaseInsensitiveCompare(target) == .orderedSame
        }
        func result() -> AXUIElement? {
            guard let window = AX.focusedWindow(AX.app(pid)),
                  let results = AX.find(in: window, maxNodes: 900, where: { el, role in
                      role == "AXListBox" || AX.string(el, kAXSubroleAttribute) == "AXDialog"
                  }) else { return nil }
            var hits: [AXUIElement] = []
            _ = AX.find(in: results, maxNodes: 900) { el, role in
                if ["AXListBoxOption", kAXRowRole, "AXOption"].contains(role), matches(el) { hits.append(el) }
                return hits.count > 1
            }
            return hits.count == 1 ? hits.first : nil
        }
        let missing = SystemFailure("slack_match", "I couldn’t find one exact Slack match.")
        try await wait("slack_results", missing.detail) { result() != nil }
        guard let item = result(), searchField(pid) == field else { throw missing }
        try press(item, pid: pid)
        try await wait("slack_header", "Slack’s conversation header didn’t match.") {
            guard let window = AX.focusedWindow(AX.app(pid)), searchField(pid) != field else { return false }
            let title = label(window).components(separatedBy: " | ").first ?? ""
            return title.trimmingCharacters(in: CharacterSet(charactersIn: "#@ ")).localizedCaseInsensitiveCompare(target) == .orderedSame ||
                AX.find(in: window) { el, role in role == "AXHeading" && matches(el) } != nil
        }
    }

    func spotlight(_ flow: SystemWorkflow) async throws {
        let failure = SystemFailure("spotlight", "Spotlight search wasn’t available.")
        func current() -> pid_t? {
            guard let pid = Apps.running(bundleId: "com.apple.Spotlight")?.processIdentifier,
                  searchField(pid) != nil, windows(pid).contains(where: { AX.bool($0, kAXFocusedAttribute) == true || AX.bool($0, kAXMainAttribute) == true }) else { return nil }
            return pid
        }
        if current() == nil { try key(.named(.space), .command, binding: 64) }
        try await wait("spotlight_field", failure.detail) { current() != nil }
        guard let pid = current(), let field = searchField(pid) else { throw failure }
        let query: String
        switch flow {
        case .spotlight: return
        case .query(let value): query = value
        case .kind(let type, let date):
            let kinds = ["pdfs": "pdf", "images": "image", "presentations": "presentation"]
            guard let kind = kinds[type.lowercased()] else { throw failure }
            query = "kind:\(kind) created:\(date)"
        case .convert(let amount, let unit, let target):
            query = "\(amount.formatted(.number.grouping(.never))) \(unit) to \(target)"
        default: throw failure
        }
        try await replace(query, pid: pid, field: field)
        if case .convert(_, _, let target) = flow {
            try await wait("conversion", "Spotlight didn’t show the converted value.") {
                windows(pid).contains { window in
                    AX.find(in: window) { el, role in
                        role == kAXStaticTextRole && label(el) != query && label(el).localizedCaseInsensitiveContains(target) && label(el).contains(where: \.isNumber)
                    } != nil
                }
            }
        }
    }

    func settings(_ flow: SystemWorkflow) async throws {
        let bundle = "com.apple.systempreferences"
        let pane: String, destination: String
        let unknown = SystemFailure("settings_target", "I couldn’t identify that settings pane.")
        switch flow {
        case .pane(let name):
            let panes = [
                "Wi-Fi": "wifi", "Displays": "Displays-Settings", "Sound": "Sound-Settings", "Bluetooth": "BluetoothSettings",
                "General": "systempreferences.GeneralSettings", "Keyboard": "Keyboard-Settings", "Focus": "Focus-Settings",
                "Appearance": "Appearance-Settings", "Network": "Network-Settings", "Battery": "Battery-Settings",
                "Accessibility": "Accessibility-Settings", "Notifications": "Notifications-Settings", "Privacy & Security": "settings.PrivacySecurity",
                "Trackpad": "Trackpad-Settings", "Mouse": "Mouse-Settings", "Desktop & Dock": "Desktop-Settings"
            ]
            func norm(_ s: String) -> String { s.lowercased().replacingOccurrences(of: "-", with: "").replacingOccurrences(of: "‑", with: "") }
            guard let entry = panes.first(where: { norm($0.key) == norm(name) }) else { throw unknown }
            pane = entry.key; destination = entry.value + ".extension"
        case .privacy(let permission):
            let permissions = ["microphone": "Microphone", "accessibility": "Accessibility", "screen recording": "ScreenCapture", "camera": "Camera", "full disk access": "AllFiles"]
            guard let anchor = permissions[permission.lowercased()] else { throw unknown }
            pane = anchor == "ScreenCapture" ? "Screen & System Audio Recording" : permission
            destination = "settings.PrivacySecurity.extension?Privacy_" + anchor
        case .shortcuts: pane = "Keyboard Shortcuts"; destination = "Keyboard-Settings.extension?Shortcuts"
        case .storage: pane = "Storage"; destination = "settings.Storage"
        case .updates: pane = "Software Update"; destination = "Software-Update-Settings.extension"
        case .login: pane = "Login Items & Extensions"; destination = "LoginItems-Settings.extension"
        default: throw unknown
        }
        try await open("x-apple.systempreferences:com.apple." + destination, bundle: bundle)
        try await wait("settings_heading", "I couldn’t verify the settings pane.", seconds: 3) {
            guard let pid = Apps.running(bundleId: bundle)?.processIdentifier, let window = AX.focusedWindow(AX.app(pid)) else { return false }
            return AX.find(in: window, skipInto: [kAXOutlineRole, kAXTableRole]) { el, role in
                [kAXWindowRole, kAXSheetRole, "AXHeading", kAXStaticTextRole].contains(role) &&
                    label(el).localizedCaseInsensitiveCompare(pane) == .orderedSame
            } != nil
        }
    }
}
