import Foundation
import JevCore

extension ConfirmationRequest {
    /// A locked consequence takes precedence over the mechanism that triggers it.
    var cardWording: (question: String, accept: String, decline: String) {
        let name = app.trimmingCharacters(in: .whitespacesAndNewlines)
        let location = name.isEmpty || name == "?" ? "" : " in \(name)"
        // Opening Terminal runs no command yet. The card names the app below the question.
        if actionKind == .openApp { return ("Open this app?", "Open", "Don’t open") }
        return switch category {
        case .send: ("Send this\(location)?", "Send", "Don’t send")
        case .delete: ("Delete this\(location)?", "Delete", "Don’t delete")
        case .pay: ("Make this payment\(location)?", "Pay", "Don’t pay")
        case .post: ("Post this\(location)?", "Post", "Don’t post")
        case .sharing: ("Share this\(location)?", "Share", "Don’t share")
        case .system: ("Make this change to your Mac?", "Change", "Don’t change")
        case .shell: ("Run this command\(location)?", "Run", "Don’t run")
        case .highRisk, .unsure:
            switch actionKind {
            case .openApp: ("Open this app?", "Open", "Don’t open")
            case .openLink: ("Open this link?", "Open", "Don’t open")
            case .click: ("Click this\(location)?", "Click", "Don’t click")
            case .type: ("Type this\(location)?", "Type", "Don’t type")
            case .pressReturn: ("Press Return\(location)?", "Press Return", "Don’t press")
            case .chooseMenuItem: ("Choose this menu item\(location)?", "Choose", "Don’t choose")
            case .other: ("Do this\(location)?", "Do it", "Don’t do it")
            }
        }
    }
}

extension ConfirmationCardModel {
    /// Pass the same timing configuration used to construct the runner.
    public convenience init(request: ConfirmationRequest, commands: any ConfirmationCommands,
                            timing: ActionRunner.Timing = .init()) {
        self.init(request: request, commands: commands, timeoutMs: timing.confirmTimeoutMs)
    }
}
