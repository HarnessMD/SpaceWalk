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
    case deny(String)

    public var isDenied: Bool { if case .deny = self { return true }; return false }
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
        // Held modifiers would turn the letters into shortcuts that no one judged.
        if !r.heldModifiers.isEmpty { return "typing while holding \(r.heldModifiers.label): release the keys first" }
        // Without a text field, letters are single-key shortcuts (in Gmail `#` deletes, `e` archives).
        if let t = r.target {
            if !t.editable { return "That isn't a text field, so nothing was typed." }
        } else if !isTextEntry(r.focused), !shellApps.contains(r.app?.bundleId.lowercased() ?? "") {
            return "No text field has focus, so nothing was typed."
        }
        return nil
    }

    public static func judge(_ r: GateRequest) -> GateVerdict {
        if r.modelUnsure { return .deny("Confidence below 50%.") }
        if r.action.elementId != nil, r.target == nil {
            return .deny("What this step needed isn't on screen any more, so nothing was done.")
        }
        switch r.action {
        case .type:
            if let reason = typingDenial(r) { return .deny(reason) }
        case .delegate(let candidate):
            switch candidate.action {
            case .pim where !r.heldModifiers.isEmpty:
                return .deny("Another shortcut is still active.")
            case .workflow where !r.heldModifiers.isEmpty:
                return .deny("Another shortcut is still active.")
            case .systemWorkflow where !r.heldModifiers.isEmpty:
                return .deny("Another shortcut is still active.")
            case .systemWorkflow(.cut), .systemWorkflow(.plain), .workflow(.type), .workflow(.dictate), .workflow(.paste), .workflow(.undo), .workflow(.selectAll), .typeText:
                if let reason = typingDenial(r) { return .deny(reason) }
            case .closeApp(let id, let name):
                guard StepCandidates.mayClose(id) else { return .deny("SpaceWalk can't close \(name).") }
            case .webSearch(let url, _, _), .openSite(let url, _):
                guard let parts = URLComponents(string: url), parts.host?.isEmpty == false,
                      ["http", "https"].contains(parts.scheme?.lowercased() ?? "") else { return .deny("Invalid web address.") }
            default: break
            }
        default: break
        }
        return .allow
    }
}
