import Foundation
import Testing
@testable import JevCore

struct LockedListGateTests {
    static func el(_ id: String, _ text: String, role: String = "button", editable: Bool = false, secure: Bool = false) -> Element {
        Element(id: id, role: role, text: text, where: "center", editable: editable, secure: secure,
                frame: Frame(x: 100, y: 100, width: 80, height: 24))
    }
    static let finder = FrontApp(bundleId: "com.apple.finder", name: "Finder")
    static let messages = FrontApp(bundleId: "com.apple.MobileSMS", name: "Messages")
    static let notes = FrontApp(bundleId: "com.apple.Notes", name: "Notes")
    static let textField = el("e05", "Note body", role: "textarea", editable: true)

    static func judge(_ a: AgentAction, held: Modifiers = [], target: Element? = nil, focused: Element? = nil,
                      app: FrontApp? = finder, risky: Bool = false) -> GateVerdict {
        LockedListGate.judge(GateRequest(action: a, heldModifiers: held, target: target, focused: focused, app: app, modelRiskHigh: risky))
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
        let mail = FrontApp(bundleId: "com.apple.mail", name: "Mail")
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
        let term = FrontApp(bundleId: "com.apple.Terminal", name: "Terminal")
        let settings = FrontApp(bundleId: "com.apple.systempreferences", name: "System Settings")
        #expect(Self.judge(.type(text: "ls", elementId: nil), focused: Self.textField, app: term).categories == [.shell])
        #expect(Self.judge(.click(elementId: "e01"), target: Self.el("e01", "Wi-Fi"), app: settings).categories == [.system])
    }

    @Test func credentialsAreNeverTyped() {
        let pw = Self.el("e02", "Password", role: "securetextfield", editable: true, secure: true)
        #expect(Self.judge(.type(text: "hunter2", elementId: "e02"), target: pw).isDenied)
        #expect(Self.judge(.type(text: "hunter2", elementId: nil), focused: pw).isDenied)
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
        let term = FrontApp(bundleId: "com.apple.Terminal", name: "Terminal")
        #expect(Self.judge(.type(text: "x", elementId: "e02"), target: pw, app: term, risky: true).isDenied)
    }
}
