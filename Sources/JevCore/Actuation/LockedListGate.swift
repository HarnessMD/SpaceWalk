import Foundation

/// The locked confirmation list (build plan section 4). None of it can be turned off: the gate
/// has no allow list and no switch. The full gate (phase 6) adds the policy layers on top.
public enum LockedCategory: String, Codable, Sendable, CaseIterable {
    case send, delete, pay, post, sharing
    /// System Settings, the keychain, installers, and log out, lock or force quit.
    case system
    /// Anything in a terminal or script app.
    case shell
    /// The decision model rated the step high or critical. The model can raise a step to
    /// confirmation; it can never lower a locked one.
    case highRisk
    /// The decision model was not confident that this is the right step.
    case unsure
}

public struct GateFinding: Codable, Sendable, Equatable {
    public var category: LockedCategory
    public var why: String
    public init(_ category: LockedCategory, _ why: String) { self.category = category; self.why = why }
}

/// Strictest wins: one deny beats any number of confirms, one confirm beats any number of allows.
public enum GateVerdict: Codable, Sendable, Equatable {
    case allow
    case confirm([GateFinding])
    case deny(String)

    public var needsConfirmation: Bool { if case .confirm = self { return true }; return false }
    public var isDenied: Bool { if case .deny = self { return true }; return false }
    public var categories: [LockedCategory] { if case .confirm(let f) = self { return f.map(\.category) }; return [] }
}

/// Everything the gate looks at for one action. It is built just before the action runs, from
/// the freshest element list, never from what the model saw.
public struct GateRequest: Sendable, Equatable {
    public var action: AgentAction
    /// The modifiers the agent is holding from earlier `holdModifiers` actions.
    public var heldModifiers: Modifiers
    /// The element the action targets, looked up fresh. Nil when the action names none or it is gone.
    public var target: Element?
    /// From `Observation.focusedField`: the text field with keyboard focus, if any.
    public var focused: FocusedField?
    public var app: AppIdentity?
    /// True when the decision model rated this step high or critical risk.
    public var modelRiskHigh: Bool
    /// True when the decision model gave this step a low probability.
    public var modelUnsure: Bool
    /// The window's default button (`AXDefaultButton`): what Return presses outside a text field.
    /// Nil when it could not be read, which makes Return need a Yes.
    public var defaultButton: Element?
    /// The focused control when it is not a text field: what Space presses. Nil when unknown.
    public var focusedControl: Element?
    /// Text recognised on screen inside the target's frame. A page can label a Send button
    /// "Next" for accessibility, so the gate judges both together.
    public var recognisedText: String?
    /// The text of the dialog or sheet the target sits in, for the OK/Continue/Yes rule.
    public var dialogText: String?
    /// Some or all of that text may be missing: the app reports none, or more than one look reads.
    public var dialogCut: Bool
    /// The front tab's host in a browser, from `Observation.pageHost`. Not used yet: a list of
    /// safe hosts can relax the browser Return rule later.
    public var pageHost: String?

    public init(action: AgentAction, heldModifiers: Modifiers = [], target: Element? = nil, focused: FocusedField? = nil,
                app: AppIdentity? = nil, modelRiskHigh: Bool = false, modelUnsure: Bool = false, defaultButton: Element? = nil,
                focusedControl: Element? = nil, recognisedText: String? = nil, dialogText: String? = nil, dialogCut: Bool = false, pageHost: String? = nil) {
        self.action = action; self.heldModifiers = heldModifiers; self.target = target
        self.focused = focused; self.app = app; self.modelRiskHigh = modelRiskHigh; self.modelUnsure = modelUnsure
        self.defaultButton = defaultButton; self.focusedControl = focusedControl
        self.recognisedText = recognisedText; self.dialogText = dialogText; self.dialogCut = dialogCut; self.pageHost = pageHost
    }
}

public enum LockedListGate {
    // MARK: app lists. Bundle ids are matched exactly, case ignored.

    public static let messagingApps: Set<String> = [
        "com.apple.mobilesms", "com.apple.mail", "com.tinyspeck.slackmacgap", "ru.keepcoder.telegram",
        "net.whatsapp.whatsapp", "com.hnc.discord", "com.microsoft.teams2", "com.microsoft.outlook",
        "com.facebook.archon", "org.whispersystems.signal-desktop",
    ]
    public static let shellApps: Set<String> = [
        "com.apple.terminal", "com.googlecode.iterm2", "dev.warp.warp-stable", "net.kovidgoyal.kitty",
        "org.alacritty", "io.alacritty", "com.mitchellh.ghostty", "com.github.wez.wezterm", "com.apple.scripteditor2",
        "com.apple.automator", "com.apple.shortcuts",
    ]
    public static let systemApps: Set<String> = [
        "com.apple.systempreferences", "com.apple.settings", "com.apple.keychainaccess", "com.apple.passwords",
        "com.apple.installer", "com.apple.diskutility", "com.apple.activitymonitor",
    ]
    /// Browsers: web chat and web mail live here, so Return in a page's text field can send.
    public static let browserApps: Set<String> = [
        "com.apple.safari", "com.apple.safaritechnologypreview", "com.google.chrome", "com.google.chrome.canary",
        "org.mozilla.firefox", "com.microsoft.edgemac", "company.thebrowser.browser", "com.brave.browser",
        "com.operasoftware.opera", "com.vivaldi.vivaldi", "com.kagi.kagimacos", "org.chromium.chromium",
        "app.zen-browser.zen", "com.duckduckgo.macos.browser",
    ]
    /// Editors with a built-in terminal: Return or a typed line break there can run a command.
    public static let editorsWithTerminal: Set<String> = [
        "com.microsoft.vscode", "com.microsoft.vscodeinsiders", "com.vscodium", "com.todesktop.230313mzl4w4u92",
        "dev.zed.zed", "dev.zed.zed-preview", "com.exafunction.windsurf",
    ]
    static func isEditorWithTerminal(_ bundle: String) -> Bool {
        editorsWithTerminal.contains(bundle) || bundle.hasPrefix("com.jetbrains.")
    }

    // MARK: fields

    /// Roles a person types into.
    static let textRoles: Set<String> = ["textfield", "textarea", "textbox", "searchfield", "combobox", "securetextfield"]

    /// True when keyboard focus is in a text field, so letters are text rather than shortcuts.
    static func isTextEntry(_ f: FocusedField?) -> Bool {
        guard let f else { return false }
        return textRoles.contains(f.role.lowercased())
    }

    static func isSearch(_ f: FocusedField?) -> Bool {
        guard let f else { return false }
        if f.role.lowercased() == "searchfield" { return true }
        return words([f.label, f.placeholder].compactMap { $0 }.joined(separator: " ")).contains("search")
    }

    static func isSearch(_ e: Element) -> Bool { e.role.lowercased() == "searchfield" || words(e.text).contains("search") }

    // MARK: labels. Matched as whole words or whole phrases in the element's text, case ignored.

    static let labelWords: [(LockedCategory, [String])] = [
        (.send, ["send", "submit", "send now", "reply all", "forward"]),
        (.delete, ["delete", "remove", "trash", "erase", "discard", "uninstall", "move to trash", "move to bin",
                   "empty trash", "empty bin", "clear history", "clear all", "deactivate", "close account",
                   "don't save", "replace", "overwrite"]),
        (.pay, ["pay", "buy", "purchase", "checkout", "check out", "place order", "confirm order", "subscribe",
                "donate", "transfer", "add card", "upgrade", "pay now", "buy now", "order", "book", "reserve",
                "sell", "confirm purchase"]),
        (.post, ["post", "publish", "tweet", "repost", "go live", "comment", "reply"]),
        (.sharing, ["share", "invite", "permissions", "permission", "grant access", "give access", "allow",
                    "make public", "change access", "add people", "collaborate", "unlock", "approve"]),
        (.system, ["log out", "sign out", "restart", "shut down", "force quit", "block"]),
    ]

    /// Buttons that only agree to what their dialog says.
    static let assentWords: Set<[String]> = [["ok"], ["okay"], ["continue"], ["yes"], ["confirm"]]

    /// The findings for pressing one button: its label and any text recognised inside it, judged
    /// together, plus the dialog rule (OK in a dialog that mentions deleting is a delete, and OK to something
    /// that can't be read in full asks).
    static func buttonFindings(label: String, recognised: String?, dialog: String?, cut: Bool) -> [GateFinding] {
        let all = [label, recognised ?? ""].filter { !$0.isEmpty }.joined(separator: " ")
        var out = labelCategories(all)
        if assentWords.contains(words(label)) {
            out += labelCategories(dialog ?? "").map {
                GateFinding($0.category, "the button agrees to a dialog about a \($0.category.rawValue) action")
            }
            if cut || words(dialog ?? "").isEmpty { out.append(GateFinding(.unsure, "SpaceWalk can't read all of what the button agrees to")) }
        }
        return out
    }

    /// The words of a label, lowercased, split on anything that is not a letter or digit.
    static func words(_ text: String) -> [String] {
        text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    }

    /// The locked categories an element's label falls under.
    public static func labelCategories(_ text: String) -> [GateFinding] {
        let w = words(text)
        guard !w.isEmpty else { return [] }
        var out: [GateFinding] = []
        for (cat, phrases) in labelWords {
            if let hit = phrases.first(where: { contains(w, words($0)) }) {
                // The reason names the list's word, never the screen text: only the card's
                // preview shows what is on screen.
                out.append(GateFinding(cat, "the control's label has the locked word \"\(hit)\""))
            }
        }
        return out
    }

    private static func contains(_ haystack: [String], _ needle: [String]) -> Bool {
        guard !needle.isEmpty, needle.count <= haystack.count else { return false }
        for i in 0...(haystack.count - needle.count) where Array(haystack[i..<(i + needle.count)]) == needle { return true }
        return false
    }

    // MARK: key combinations

    /// The locked categories one key press falls under, judged on every modifier in force.
    public static func comboFindings(_ combo: KeyCombo, focused: FocusedField?, app: AppIdentity?) -> [GateFinding] {
        let m = combo.modifiers
        let bundle = app?.bundleId.lowercased() ?? ""
        let editingText = isTextEntry(focused) && focused?.secure != true
        var out: [GateFinding] = []
        switch combo.key {
        case .named(.delete), .named(.forwardDelete):
            if m.contains(.command) {
                out.append(GateFinding(.delete, "\(combo.label) deletes or moves to the trash"))
            } else if !editingText {
                out.append(GateFinding(.delete, "\(combo.label) outside a text field can delete the selection"))
            }
        case .named(.return), .named(.enter):
            if m.contains(.command) {
                out.append(GateFinding(.send, "\(combo.label) sends or submits in many apps"))
            } else if messagingApps.contains(bundle) {
                out.append(GateFinding(.send, "\(combo.label) sends in \(app?.name ?? bundle)"))
            } else if browserApps.contains(bundle), isTextEntry(focused), !isSearch(focused) {
                out.append(GateFinding(.send, "\(combo.label) in a web page's text field can send (web chat or mail)"))
            }
            if !m.contains(.command), isEditorWithTerminal(bundle) {
                out.append(GateFinding(.shell, "\(combo.label) can run a command in \(app?.name ?? bundle)'s terminal"))
            }
        case .named(.escape) where m.contains(.command) && m.contains(.option):
            out.append(GateFinding(.system, "\(combo.label) opens Force Quit"))
        case .character(let c):
            let c = c.lowercased()
            if c == "q", m.contains(.command), m.contains(.shift) || m.contains(.control) {
                out.append(GateFinding(.system, "\(combo.label) logs out or locks the Mac"))
            }
            if c == "d", m == [.command, .shift], bundle == "com.apple.mail" {
                out.append(GateFinding(.send, "\(combo.label) sends in Mail"))
            }
        default:
            break
        }
        return out
    }

    // MARK: the gate

    private static func typingDenial(_ r: GateRequest) -> String? {
        if r.target?.secure == true || (r.target == nil && r.focused?.secure == true) {
            return "credentials are never typed: the field is handed back to you"
        }
        // Held modifiers would turn the letters into shortcuts that no one judged.
        if !r.heldModifiers.isEmpty { return "typing while holding \(r.heldModifiers.label): release the keys first" }
        // Without a text field, letters are single-key shortcuts (in Gmail `#` deletes, `e` archives).
        if let t = r.target {
            if !t.editable { return "That isn't a text field, so nothing was typed." }
        } else if !isTextEntry(r.focused) {
            return "No text field has focus, so nothing was typed."
        }
        return nil
    }

    private static func typingFindings(_ text: String, _ r: GateRequest) -> [GateFinding] {
        let bundle = r.app?.bundleId.lowercased() ?? ""
        guard text.contains(where: { $0 == "\n" || $0 == "\r" }) else { return [] }
        var out: [GateFinding] = []
        if messagingApps.contains(bundle) {
            out.append(GateFinding(.send, "a line break sends in \(r.app?.name ?? bundle)"))
        } else if browserApps.contains(bundle), !(r.target.map(isSearch) ?? isSearch(r.focused)) {
            out.append(GateFinding(.send, "a line break in a web page's text field can send (web chat or mail)"))
        }
        if isEditorWithTerminal(bundle) {
            out.append(GateFinding(.shell, "a line break can run a command in \(r.app?.name ?? bundle)'s terminal"))
        }
        return out
    }

    /// Return and Space outside a text field press a button: the window's default button for
    /// Return, the focused control for Space. That button is judged; if it can't be read, ask.
    private static func buttonKeyFindings(_ combo: KeyCombo, _ r: GateRequest) -> [GateFinding] {
        guard !combo.modifiers.contains(.command), !isTextEntry(r.focused) else { return [] }
        let pressed: Element?, what: String
        switch combo.key {
        case .named(.return), .named(.enter): pressed = r.defaultButton; what = "the window's default button"
        case .named(.space), .character(" "): pressed = r.focusedControl; what = "the focused control"
        default: return []
        }
        guard let pressed, !words(pressed.text).isEmpty else {
            return [GateFinding(.send, "\(combo.label) presses \(what), which can't be read")]
        }
        return buttonFindings(label: pressed.text, recognised: nil, dialog: r.dialogText, cut: r.dialogCut)
    }

    /// A click on a button. In apps that send or delete, a button with no readable label asks.
    private static func clickFindings(_ t: Element, _ r: GateRequest) -> [GateFinding] {
        var out = buttonFindings(label: t.text, recognised: r.recognisedText, dialog: r.dialogText, cut: r.dialogCut)
        let bundle = r.app?.bundleId.lowercased() ?? ""
        let unlabelled = t.fromPixels == true || words(t.text).isEmpty && words(r.recognisedText ?? "").isEmpty
        if unlabelled, t.role.lowercased() == "button" || t.isRecognisedText, messagingApps.contains(bundle) || browserApps.contains(bundle) {
            out.append(GateFinding(.send, "an unlabelled button in \(r.app?.name ?? bundle) could send or delete"))
        }
        // The app gives it no name. One read from the screen can be misread or out of date, so it never spares the question.
        if t.fromPixels == true { out.append(GateFinding(.unsure, "the control's name was read from the screen, so it may be wrong")) }
        return out
    }

    /// These actions name their own destination, independent of the front app.
    private static func opens(_ action: AgentAction) -> Bool {
        guard case .delegate(let c) = action else { return false }
        switch c.action {
        case .openApp, .closeApp, .openSite, .webSearch: return true
        default: return false
        }
    }

    private static func isWebAddress(_ url: String) -> Bool {
        guard let parts = URLComponents(string: url), let host = parts.host, !host.isEmpty else { return false }
        return ["http", "https"].contains(parts.scheme?.lowercased() ?? "")
    }

    public static func judge(_ r: GateRequest) -> GateVerdict {
        var findings: [GateFinding] = []
        let bundle = r.app?.bundleId.lowercased() ?? ""

        // An action that names an element must find it on the fresh screen.
        if r.action.elementId != nil, r.target == nil {
            return .deny("What this step needed isn't on screen any more, so nothing was done.")
        }

        // Judge the named destination for launches, quits and web requests.
        let opensElsewhere = opens(r.action)
        if !opensElsewhere, shellApps.contains(bundle) {
            findings.append(GateFinding(.shell, "\(r.app?.name ?? bundle) runs commands"))
        }
        if !opensElsewhere, systemApps.contains(bundle) {
            findings.append(GateFinding(.system, "\(r.app?.name ?? bundle) changes system settings or secrets"))
        }

        switch r.action {
        case .click:
            if let t = r.target { findings += clickFindings(t, r) }
        case .key(let combo):
            let full = KeyCombo(combo.key, combo.modifiers.union(r.heldModifiers))
            findings += comboFindings(full, focused: r.focused, app: r.app)
            findings += buttonKeyFindings(full, r)
        case .type(let text, _):
            if let deny = typingDenial(r) { return .deny(deny) }
            findings += typingFindings(text, r)
        case .delegate(let c):
            switch c.action {
            case .spotifySearch:
                break // The executor fixes both the app and the search scheme.
            case .openFile:
                break // LocalDocuments restricts the search scope and validates each result.
            case .openApp(let id, let name):
                if id.isEmpty { findings.append(GateFinding(.shell, "opens \(name), an app SpaceWalk can't identify")) }
                if shellApps.contains(id.lowercased()) { findings.append(GateFinding(.shell, "opens \(name), which runs commands")) }
                if systemApps.contains(id.lowercased()) { findings.append(GateFinding(.system, "opens \(name), which changes system settings or secrets")) }
            case .closeApp(let id, let name):
                guard StepCandidates.mayClose(id) else { return .deny("SpaceWalk can't close \(name).") }
            case .menuItem(_, let path):
                findings += labelCategories(path)
            case .clickElement:
                if let t = r.target { findings += clickFindings(t, r) }
            case .typeText(let text, _):
                if let deny = typingDenial(r) { return .deny(deny) }
                findings += typingFindings(c.payload ?? text, r)
            case .pressEnter:
                let combo = KeyCombo(.named(.return), r.heldModifiers)
                findings += comboFindings(combo, focused: r.focused, app: r.app)
                findings += buttonKeyFindings(combo, r)
            case .pressEscape:
                findings += comboFindings(KeyCombo(.named(.escape), r.heldModifiers), focused: r.focused, app: r.app)
            case .openSite(let url, _), .webSearch(let url, _, _):
                // Other links can run things: shortcuts:// starts a shortcut.
                if !isWebAddress(url) { findings.append(GateFinding(.shell, "opens a link that isn't a web page")) }
            case .newNote, .takePhoto, .scroll, .goBack:
                break
            }
        case .scroll, .holdModifiers, .releaseModifiers:
            break
        }

        if r.modelRiskHigh { findings.append(GateFinding(.highRisk, "the decision model rated this step high risk")) }
        if r.modelUnsure { findings.append(GateFinding(.unsure, "SpaceWalk isn't sure this is the step you asked for")) }

        // One finding per category, first reason kept.
        var seen = Set<LockedCategory>()
        let unique = findings.filter { seen.insert($0.category).inserted }
        return unique.isEmpty ? .allow : .confirm(unique)
    }
}
