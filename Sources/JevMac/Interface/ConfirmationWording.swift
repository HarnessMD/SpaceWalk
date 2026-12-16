import JevCore

extension ConfirmationRequest {
    /// A locked consequence takes precedence over the mechanism that triggers it.
    var cardWording: (question: String, accept: String, decline: String) {
        switch category {
        case .send: ("Send this in \(app)?", "Send", "Don’t send")
        case .delete: ("Delete this in \(app)?", "Delete", "Don’t delete")
        case .pay: ("Make this payment in \(app)?", "Pay", "Don’t pay")
        case .post: ("Post this in \(app)?", "Post", "Don’t post")
        case .sharing: ("Share this in \(app)?", "Share", "Don’t share")
        case .system: ("Make this change to your Mac?", "Change", "Don’t change")
        case .shell: ("Run this command in \(app)?", "Run", "Don’t run")
        case .highRisk:
            switch actionKind {
            case .openLink: ("Open this link in \(app)?", "Open", "Don’t open")
            case .click: ("Click this in \(app)?", "Click", "Don’t click")
            case .type: ("Type this in \(app)?", "Type", "Don’t type")
            case .pressReturn: ("Press Return in \(app)?", "Press Return", "Don’t press")
            case .chooseMenuItem: ("Choose this menu item in \(app)?", "Choose", "Don’t choose")
            case .other: ("Do this in \(app)?", "Do it", "Don’t do it")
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
