import AppKit
import JevCore

extension ComposeTask {
    // Never choose between two matching controls or assume that a partial traversal was unique.
    func unique(_ root: AXUIElement, matching: (AXUIElement, String) -> Bool) throws -> AXUIElement? {
        var queue = [root], index = 0, hit: AXUIElement?
        while index < queue.count {
            try Task.checkCancellation()
            guard Mono.now() < deadline else { throw WritingError.limit }
            guard index < 10000 else { throw PIMFailure("editor_limit", "The page is too large to identify a unique editor or control.") }
            let node = queue[index]
            index += 1
            let role = AX.string(node, kAXRoleAttribute) ?? ""
            if role == "AXWebArea" && index > 1 { continue }
            if matching(node, role) {
                guard hit == nil else { throw PIMFailure("ambiguous", "More than one draft or control matched.") }
                hit = node
            } else if role != kAXButtonRole && role != kAXTextAreaRole && role != kAXTextFieldRole {
                queue += AX.children(node)
            }
        }
        return hit
    }

    func button(_ root: AXUIElement, _ label: String) throws -> AXUIElement? {
        try unique(root) { node, role in
            role == kAXButtonRole && AX.bool(node, kAXEnabledAttribute) != false &&
            names(node).contains { $0 == label || $0.hasPrefix(label + " (") }
        }
    }

    func bindBody() throws -> Bool {
        try check()
        guard let root = page ?? AX.focusedWindow(AX.app(app.pid)) else { return false }
        guard let body = try unique(root, matching: { el, role in
            guard role == kAXTextAreaRole || role == kAXTextFieldRole || AX.bool(el, "AXEditable") == true else { return false }
            if plan.target == "Notes" { return role == kAXTextAreaRole && AX.bool(el, "AXEditable") != false }
            return names(el).contains { ["message body", "message body, editable", "body", "message content"].contains($0) }
        }) else { return false }
        let isFocused = AX.focusedElement(pid: app.pid).map { CFEqual($0, body) } ?? false
        try bind(body, requireFocus: isFocused)
        if plan.id != "gmail.send" && !plan.reply && !plan.forward && !expected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw PIMFailure("not_empty", "The editor already contains text.")
        }
        return true
    }

    func webMail() async throws {
        let gmail = plan.target == "Gmail"
        if plan.id == "gmail.send" {
            // Never switch drafts or tabs to send. Require the user's focused, nonempty body.
            guard Browser.isBrowser(app.bundleId), let web = Browser.webArea(pid: app.pid), rightSite(web) else {
                throw PIMFailure("draft", "Focus the Gmail draft to send.")
            }
            page = web
            guard try bindBody(), focused, !expected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let send = try button(web, "send") else {
                throw PIMFailure("draft", "Focus the nonempty Gmail draft before sending.")
            }
            try check()
            guard let editor, AX.focusedElement(pid: app.pid).map({ CFEqual($0, editor) }) == true,
                  AX.string(editor, kAXValueAttribute) == expected else { throw WritingError.interrupted }
            try await pressSend(send, editor: editor)
            return
        }
        if plan.reply || plan.forward {
            guard Browser.isBrowser(app.bundleId), let web = Browser.webArea(pid: app.pid), rightSite(web) else {
                throw PIMFailure("thread", "Open the email to reply to or forward first.")
            }
            page = web
            guard let control = try button(web, plan.forward ? "forward" : "reply") else {
                throw PIMFailure("reply", "Couldn’t identify one reply or forward button.")
            }
            try check()
            guard AX.press(control) else { throw WritingError.interrupted }
        } else if gmail, !privateOrigin, try await gmailTab() {
            if plan.id == "gmail.inbox" { return }
            guard let page else { throw WritingError.interrupted }
            var compose: AXUIElement?
            deadline = Mono.now() + 5
            do {
                try await wait {
                    try self.check()
                    compose = try self.button(page, "compose")
                    return compose != nil
                }
            } catch WritingError.limit {
                throw PIMFailure("compose", "Gmail’s Compose button wasn’t ready.")
            }
            try check()
            guard let compose else { throw PIMFailure("compose", "Gmail’s Compose button wasn’t ready.") }
            switch AXUIElementPerformAction(compose, kAXPressAction as CFString) {
            case .success, .cannotComplete: break // wait for the header, never press twice
            default: throw PIMFailure("compose", "Gmail didn’t accept the Compose press.")
            }
            // Never press twice while the editor is opening.
            deadline = Mono.now() + 5
        } else {
            // Only a fixed URL enters browser history. Fill the headers locally.
            let url = URL(string: plan.id == "gmail.inbox" ? "https://mail.google.com/mail/" : gmail ? "https://mail.google.com/mail/?view=cm&fs=1" :
                                          "https://outlook.office.com/mail/deeplink/compose")
            // Compare only the web-area identity so the outgoing tab cannot be mistaken for the new draft.
            let previous = Browser.isBrowser(app.bundleId) ? Browser.webArea(pid: app.pid) : nil
            try checkStart()
            let browser = app.bundleId == "com.google.Chrome" ? Apps.url(bundleId: app.bundleId, name: "") : nil
            guard let link = url, await Apps.open(url: link, inAppAt: browser) else { throw PIMFailure("launch", "Couldn’t open web mail.") }
            try await wait {
                let front = Apps.frontmost()
                guard Browser.isBrowser(front.bundleId), let web = Browser.webArea(pid: front.pid),
                      self.rightSite(web), previous.map({ !CFEqual($0, web) }) ?? true else { return false }
                self.app = front
                self.page = web
                return true
            }
        }
        if plan.id == "gmail.inbox" { try check(); return }
        guard let page else { throw WritingError.interrupted }
        if !plan.reply {
            try await wait {
                try self.check()
                return try self.header(page, "to") != nil
            }
            if let address { try await fillHeader(page, "to", address) }
            if !plan.forward, let subject = plan.subject { try await fillHeader(page, "subject", subject) }
        }
        if plan.literal != nil || plan.instruction != nil { try await wait { try self.bindBody() } }
    }

    private func header(_ root: AXUIElement, _ name: String) throws -> AXUIElement? {
        try unique(root) { el, role in
            [kAXTextFieldRole, kAXComboBoxRole, kAXTextAreaRole].contains(role) &&
            AX.string(el, kAXSubroleAttribute) != kAXSecureTextFieldSubrole &&
            self.names(el).contains { $0 == name || $0 == name + " recipients" || $0 == "add a " + name }
        }
    }

    private func fillHeader(_ root: AXUIElement, _ name: String, _ value: String) async throws {
        guard !value.contains(where: \.isNewline), let field = try header(root, name),
              AX.string(field, kAXValueAttribute) == "" else {
            throw PIMFailure("header", "Couldn’t verify an empty message header.")
        }
        try check()
        guard AX.setValue(field, value) else { throw WritingError.interrupted }
        try await wait { AX.string(field, kAXValueAttribute) == value }
    }

    func appleMail() async throws {
        try await activate("com.apple.mail")
        let task = PIMTask(workflow: .inbox, origin: app, enabled: enabled)
        let program: String
        if plan.reply || plan.forward {
            let operation = plan.reply ? "reply (item 1 of chosenMessages) with opening window without reply to all" :
                                         "forward (item 1 of chosenMessages) with opening window"
            program = """
            set chosenMessages to get selection
            if (count chosenMessages) is not 1 then return false
            if arg2 is not "" then
                if (id of item 1 of chosenMessages as text) is not arg2 then return false
            end if
            set draftItem to \(operation)
            """
        } else {
            program = "set draftItem to make new outgoing message with properties {subject:arg1, visible:true}"
        }
        try await task.script(program + """

        if arg0 is not "" then
            tell draftItem to make new to recipient at end of to recipients with properties {address:arg0}
            if address of first to recipient of draftItem is not arg0 then return false
        end if
        return (visible of draftItem)
        """, [address ?? "", plan.subject ?? "", mailID.map(String.init) ?? ""])
        if plan.literal != nil || plan.instruction != nil { try await wait { try self.bindBody() } }
    }

    func finish() async throws {
        try check()
        guard plan.send else { return }
        guard wrote, let editor, let root = page ?? window, AX.string(editor, kAXValueAttribute) == expected,
              let send = try button(root, "send") else { throw PIMFailure("send", "Couldn’t verify the message and Send button.") }
        if let address {
            let wanted = address.lowercased()
            guard try unique(root, matching: { el, role in
                guard role != kAXTextAreaRole, !CFEqual(el, editor) else { return false }
                return self.names(el).contains { $0 == wanted || $0.hasSuffix("<" + wanted + ">") }
                    || (self.names(el).contains("to") && AX.string(el, kAXValueAttribute)?.lowercased() == wanted)
            }) != nil else { throw PIMFailure("recipient", "Couldn’t verify the recipient. The message remains a draft.") }
        }
        try check()
        guard AX.string(editor, kAXValueAttribute) == expected else { throw WritingError.interrupted }
        try await pressSend(send, editor: editor)
    }

    private func pressSend(_ button: AXUIElement, editor: AXUIElement) async throws {
        switch AXUIElementPerformAction(button, kAXPressAction as CFString) {
        case .success: break
        case .cannotComplete: throw UncheckedInput()
        default: throw WritingError.interrupted
        }
        do {
            try await wait {
                AX.string(editor, kAXValueAttribute) == "" ||
                    editorStatus(editor) == .invalidUIElement
            }
        } catch WritingError.limit { throw UncheckedInput() }
    }

    private func editorStatus(_ editor: AXUIElement) -> AXError {
        var role: CFTypeRef?
        return AXUIElementCopyAttributeValue(editor, kAXRoleAttribute as CFString, &role)
    }
}
