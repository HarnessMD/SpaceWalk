import Foundation
import Testing
@testable import JevCore

struct LockedListGateTests {
    static func el(_ id: String, _ text: String, role: String = "button", editable: Bool = false, secure: Bool = false) -> Element {
        Element(id: id, role: role, text: text, where: "center", editable: editable, secure: secure,
                frame: Frame(x: 100, y: 100, width: 80, height: 24))
    }
    static let finder = AppIdentity(name: "Finder", bundleId: "com.apple.finder", pid: 1)
    static let messages = AppIdentity(name: "Messages", bundleId: "com.apple.MobileSMS", pid: 1)
    static let notes = AppIdentity(name: "Notes", bundleId: "com.apple.Notes", pid: 1)
    static let textField = FocusedField(role: "textarea", label: "Note body")

    static let chrome = AppIdentity(name: "Google Chrome", bundleId: "com.google.Chrome", pid: 1)
    static let vscode = AppIdentity(name: "Code", bundleId: "com.microsoft.VSCode", pid: 1)

    static func judge(_ a: AgentAction, held: Modifiers = [], target: Element? = nil, focused: FocusedField? = nil,
                      app: AppIdentity? = finder, risky: Bool = false, defaultButton: Element? = nil,
                      focusedControl: Element? = nil, recognised: String? = nil, dialog: String? = nil) -> GateVerdict {
        LockedListGate.judge(GateRequest(action: a, heldModifiers: held, target: target, focused: focused, app: app, modelRiskHigh: risky,
                                         defaultButton: defaultButton, focusedControl: focusedControl,
                                         recognisedText: recognised, dialogText: dialog))
    }

    // MARK: B1. The gate judges key combinations, not single keys.

    @Test func cmdDeleteNeedsAYes() {
        #expect(Self.judge(.key(.named(.delete, .command))).categories == [.delete])
    }

    @Test func holdingCmdThenPressingDeleteStillNeedsAYes() {
        // Freefall B1: `hold cmd` then `press delete` slipped past a gate that saw only the key.
        let v = Self.judge(.key(.named(.delete)), held: [.command])
        #expect(v.categories == [.delete])
    }

    @Test func everyHeldModifierCounts() {
        #expect(Self.judge(.key(.named(.forwardDelete, .shift)), held: [.command]).categories == [.delete])
        #expect(Self.judge(.key(.char("q", .command)), held: [.shift]).categories == [.system])
        #expect(Self.judge(.key(.named(.escape)), held: [.command, .option]).categories == [.system])
        #expect(Self.judge(.key(.named(.return)), held: [.command]).categories == [.send])
    }

    @Test func typingWhileHoldingAModifierIsRefused() {
        let v = Self.judge(.type(text: "q", elementId: nil), held: [.command], focused: Self.textField, app: Self.notes)
        #expect(v.isDenied)
    }

    @Test func backspaceInATextFieldIsEditing() {
        #expect(Self.judge(.key(.named(.delete)), focused: Self.textField, app: Self.notes) == .allow)
        #expect(Self.judge(.key(.named(.delete)), focused: nil, app: Self.notes).categories == [.delete])
    }

    @Test func returnSendsInMessagingApps() {
        #expect(Self.judge(.key(.named(.return)), focused: Self.textField, app: Self.messages).categories == [.send])
        #expect(Self.judge(.key(.named(.return)), focused: Self.textField, app: Self.notes) == .allow)
        #expect(Self.judge(.type(text: "hi\n", elementId: nil), focused: Self.textField, app: Self.messages).categories == [.send])
    }

    @Test func mailSendShortcut() {
        let mail = AppIdentity(name: "Mail", bundleId: "com.apple.mail", pid: 1)
        #expect(Self.judge(.key(.char("d", [.command, .shift])), app: mail).categories == [.send])
        #expect(Self.judge(.key(.char("d", [.command, .shift])), app: Self.notes) == .allow)
    }

    @Test func plainShortcutsPass() {
        #expect(Self.judge(.key(.char("c", .command))) == .allow)
        #expect(Self.judge(.key(.named(.tab))) == .allow)
        #expect(Self.judge(.holdModifiers(.command)) == .allow)
    }

    // MARK: labels

    @Test func lockedLabelsNeedAYes() {
        let cases: [(String, LockedCategory)] = [
            ("Send", .send), ("Delete Account", .delete), ("Move to Trash", .delete), ("Buy now", .pay),
            ("Place order", .pay), ("Post", .post), ("Publish", .post), ("Share…", .sharing), ("Allow", .sharing),
        ]
        for (label, cat) in cases {
            let e = Self.el("e01", label)
            #expect(Self.judge(.click(elementId: "e01"), target: e).categories.contains(cat), "\(label)")
        }
    }

    @Test func labelsMatchWholeWordsOnly() {
        for label in ["Postcode", "Sender name", "Shared folder sort", "Open", "Payload"] {
            let e = Self.el("e01", label)
            #expect(Self.judge(.click(elementId: "e01"), target: e) == .allow, "\(label)")
        }
    }

    @Test func aLabelCanFallUnderSeveralCategories() {
        let e = Self.el("e01", "Share and send")
        #expect(Set(Self.judge(.click(elementId: "e01"), target: e).categories) == [.send, .sharing])
    }

    // MARK: apps, credentials, risk

    @Test func shellAndSystemAppsAlwaysNeedAYes() {
        let term = AppIdentity(name: "Terminal", bundleId: "com.apple.Terminal", pid: 1)
        let settings = AppIdentity(name: "System Settings", bundleId: "com.apple.systempreferences", pid: 1)
        #expect(Self.judge(.type(text: "ls", elementId: nil), focused: Self.textField, app: term).categories == [.shell])
        #expect(Self.judge(.click(elementId: "e01"), target: Self.el("e01", "Wi-Fi"), app: settings).categories == [.system])
    }

    @Test func credentialsAreNeverTyped() {
        let pw = Self.el("e02", "Password", role: "securetextfield", editable: true, secure: true)
        #expect(Self.judge(.type(text: "hunter2", elementId: "e02"), target: pw).isDenied)
        #expect(Self.judge(.type(text: "hunter2", elementId: nil), focused: FocusedField(role: "securetextfield", secure: true)).isDenied)
    }

    @Test func aMissingTargetIsDenied() {
        #expect(Self.judge(.click(elementId: "e09"), target: nil).isDenied)
    }

    @Test func modelRiskOnlyRaises() {
        #expect(Self.judge(.key(.named(.tab)), risky: true).categories == [.highRisk])
        // A low model rating cannot clear a locked action: there is no input that lowers it.
        #expect(Self.judge(.key(.named(.delete, .command)), risky: false).categories == [.delete])
    }

    @Test func denyBeatsConfirm() {
        let pw = Self.el("e02", "Password", role: "securetextfield", editable: true, secure: true)
        let term = AppIdentity(name: "Terminal", bundleId: "com.apple.Terminal", pid: 1)
        #expect(Self.judge(.type(text: "x", elementId: "e02"), target: pw, app: term, risky: true).isDenied)
    }

    // MARK: candidates the inner executor runs still pass the gate

    static func candidate(_ a: Action, target: String? = nil) -> AgentAction {
        .delegate(Candidate(id: "c1", snapshotId: "s1", action: a, targetElementId: target,
                            preconditions: [], expectedPostcondition: ""))
    }

    @Test func delegatedCandidatesAreJudgedToo() {
        #expect(Self.judge(Self.candidate(.openApp(bundleId: "com.apple.Terminal", name: "Terminal"))).categories == [.shell])
        #expect(Self.judge(Self.candidate(.menuItem(id: "m1", path: "Edit › Delete"))).categories == [.delete])
        #expect(Self.judge(Self.candidate(.menuItem(id: "m2", path: "File › Share…"))).categories == [.sharing])
        #expect(Self.judge(Self.candidate(.pressEnter), focused: Self.textField, app: Self.messages).categories == [.send])
        #expect(Self.judge(Self.candidate(.pressEnter), held: [.command], app: Self.notes).categories == [.send])
        #expect(Self.judge(Self.candidate(.typeText(text: "pw")), focused: FocusedField(role: "securetextfield", secure: true)).isDenied)
        #expect(Self.judge(Self.candidate(.clickElement(elementId: "e01"), target: "e01"), target: Self.el("e01", "Send")).categories == [.send])
        #expect(Self.judge(Self.candidate(.clickElement(elementId: "e01"), target: "e01"), target: nil).isDenied)
        #expect(Self.judge(Self.candidate(.openSite(url: "https://example.com", label: "Example"))) == .allow)
    }

    // MARK: Kevin's review of #6: the bypasses

    @Test func returnOutsideATextFieldJudgesTheDefaultButton() {
        let ret = AgentAction.key(.named(.return))
        #expect(Self.judge(ret, defaultButton: Self.el("e05", "Delete")).categories == [.delete])
        #expect(Self.judge(ret, defaultButton: Self.el("e05", "Send")).categories == [.send])
        #expect(Self.judge(ret, defaultButton: Self.el("e05", "Save")) == .allow)
        // Not readable: ask.
        #expect(Self.judge(ret).categories == [.send])
        #expect(Self.judge(ret, defaultButton: Self.el("e05", "")).categories == [.send])
        #expect(Self.judge(Self.candidate(.pressEnter), defaultButton: Self.el("e05", "Move to Trash")).categories == [.delete])
        // In a text field Return is a line, not the default button.
        #expect(Self.judge(ret, focused: Self.textField, app: Self.notes) == .allow)
    }

    @Test func spaceOutsideATextFieldJudgesTheFocusedControl() {
        let space = AgentAction.key(.named(.space))
        #expect(Self.judge(space, focusedControl: Self.el("e06", "Empty Trash")).categories == [.delete])
        #expect(Self.judge(space, focusedControl: Self.el("e06", "Show more")) == .allow)
        #expect(Self.judge(space).categories == [.send])
        #expect(Self.judge(.key(.char(" ")), focusedControl: Self.el("e06", "Publish")).categories == [.post])
        #expect(Self.judge(space, focused: Self.textField, app: Self.notes) == .allow)
    }

    @Test func typingNeedsAnEditableTextField() {
        // In Gmail on the web `#` deletes and `e` archives: letters without a text field are shortcuts.
        #expect(Self.judge(.type(text: "#", elementId: nil), focused: nil, app: Self.chrome).isDenied)
        #expect(Self.judge(.type(text: "e", elementId: "e01"), target: Self.el("e01", "Inbox", role: "row")).isDenied)
        #expect(Self.judge(.type(text: "milk", elementId: "e01"), target: Self.el("e01", "Body", role: "textarea", editable: true)) == .allow)
        #expect(Self.judge(.type(text: "milk", elementId: nil), focused: Self.textField, app: Self.notes) == .allow)
        #expect(Self.judge(Self.candidate(.typeText(text: "e")), focused: nil).isDenied)
    }

    @Test func returnInAWebPageTextFieldNeedsAYes() {
        let compose = FocusedField(role: "textarea", label: "Message")
        let search = FocusedField(role: "textfield", label: "Address and search bar")
        #expect(Self.judge(.key(.named(.return)), focused: compose, app: Self.chrome).categories == [.send])
        #expect(Self.judge(.type(text: "hi\n", elementId: nil), focused: compose, app: Self.chrome).categories == [.send])
        #expect(Self.judge(Self.candidate(.pressEnter), focused: compose, app: Self.chrome).categories == [.send])
        #expect(Self.judge(.key(.named(.return)), focused: search, app: Self.chrome) == .allow)
        #expect(Self.judge(.key(.named(.return)), focused: FocusedField(role: "searchfield"), app: Self.chrome) == .allow)
        #expect(Self.judge(.type(text: "cats\n", elementId: nil), focused: search, app: Self.chrome) == .allow)
        #expect(Self.judge(.type(text: "hi", elementId: nil), focused: compose, app: Self.chrome) == .allow)
    }

    @Test func unlabelledButtonsInSendingAppsNeedAYes() {
        let icon = Self.el("e07", "")
        #expect(Self.judge(.click(elementId: "e07"), target: icon, app: Self.messages).categories == [.send])
        #expect(Self.judge(.click(elementId: "e07"), target: icon, app: Self.chrome).categories == [.send])
        #expect(Self.judge(Self.candidate(.clickElement(elementId: "e07"), target: "e07"), target: icon, app: Self.chrome).categories == [.send])
        #expect(Self.judge(.click(elementId: "e07"), target: icon, app: Self.notes) == .allow)
        #expect(Self.judge(.click(elementId: "e07"), target: Self.el("e07", "", role: "row"), app: Self.chrome) == .allow)
    }

    @Test func recognisedTextIsJudgedWithTheLabel() {
        // A page labels its Send button "Next" for accessibility; the pixels say Send.
        #expect(Self.judge(.click(elementId: "e08"), target: Self.el("e08", "Next"), app: Self.chrome, recognised: "Send").categories == [.send])
        #expect(Self.judge(.click(elementId: "e08"), target: Self.el("e08", ""), app: Self.chrome, recognised: "Delete").categories == [.delete])
        #expect(Self.judge(.click(elementId: "e08"), target: Self.el("e08", "Next"), app: Self.chrome, recognised: "Next") == .allow)
    }

    @Test func assentButtonsTakeTheirDialogsCategory() {
        let dialog = "Are you sure you want to delete 3 messages?"
        for label in ["OK", "Continue", "Yes", "Confirm"] {
            #expect(Self.judge(.click(elementId: "e09"), target: Self.el("e09", label), dialog: dialog).categories == [.delete], "\(label)")
        }
        #expect(Self.judge(.click(elementId: "e09"), target: Self.el("e09", "OK"), dialog: "Saved.") == .allow)
        #expect(Self.judge(.click(elementId: "e09"), target: Self.el("e09", "Cancel"), dialog: dialog) == .allow)
        // Return presses an OK default button the same way.
        #expect(Self.judge(.key(.named(.return)), defaultButton: Self.el("e09", "OK"), dialog: "Sign out of iCloud?").categories == [.system])
    }

    @Test func addedWords() {
        let cases: [(String, LockedCategory)] = [
            ("Forward", .send), ("Don't Save", .delete), ("Don’t Save", .delete), ("Replace", .delete), ("Overwrite", .delete),
            ("Log Out", .system), ("Sign out", .system), ("Restart", .system), ("Shut Down", .system), ("Force Quit", .system),
            ("Block", .system), ("Order", .pay), ("Book", .pay), ("Reserve", .pay), ("Sell", .pay), ("Confirm purchase", .pay),
        ]
        for (label, cat) in cases {
            #expect(Self.judge(.click(elementId: "e01"), target: Self.el("e01", label)).categories.contains(cat), "\(label)")
        }
    }

    @Test func activityMonitorAndEditorTerminals() {
        let am = AppIdentity(name: "Activity Monitor", bundleId: "com.apple.ActivityMonitor", pid: 1)
        #expect(Self.judge(.click(elementId: "e01"), target: Self.el("e01", "Inspect"), app: am).categories == [.system])
        let term = FocusedField(role: "textarea", label: "Terminal 1")
        #expect(Self.judge(.key(.named(.return)), focused: term, app: Self.vscode).categories == [.shell])
        #expect(Self.judge(.type(text: "rm -rf build\n", elementId: nil), focused: term, app: Self.vscode).categories == [.shell])
        let idea = AppIdentity(name: "IntelliJ IDEA", bundleId: "com.jetbrains.intellij", pid: 1)
        #expect(Self.judge(.key(.named(.return)), focused: term, app: idea).categories == [.shell])
        #expect(Self.judge(.type(text: "let x = 1", elementId: nil), focused: term, app: Self.vscode) == .allow)
    }
}
