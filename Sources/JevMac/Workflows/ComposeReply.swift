import AppKit
import JevCore

extension ComposeTask {
    private var noMessage: PIMFailure {
        PIMFailure("reply_target", "Select one visible message to reply to.")
    }

    // Read only a static leaf inside the verified message. Never concatenate a
    // transcript, accessibility descriptions, editor values or quoted replies.
    private func visibleBody(_ root: AXUIElement, inside view: AXUIElement, mail: Bool) throws -> String {
        guard let window = AX.focusedWindow(AX.app(app.pid)), let bounds = AX.frame(window),
              let frame = AX.frame(view) else { throw noMessage }
        var stack = [root], parts = [String](), count = 0
        while let node = stack.popLast() {
            try Task.checkCancellation()
            count += 1
            guard count <= 180, Mono.now() < deadline else { throw WritingError.limit }
            guard AX.bool(node, "AXHidden") != true, let role = AX.string(node, kAXRoleAttribute),
                  AX.string(node, kAXSubroleAttribute) != kAXSecureTextFieldSubrole else { throw noMessage }
            if role == kAXStaticTextRole {
                guard let f = AX.frame(node), f.width > 0, f.height > 0,
                      [bounds, frame].allSatisfy({ f.x >= $0.x && f.y >= $0.y &&
                          f.x + f.width <= $0.x + $0.width && f.y + f.height <= $0.y + $0.height }),
                      let value = AX.string(node, kAXValueAttribute) else { break }
                parts.append(value)
                if mail && parts.joined().count >= 2000 { break }
            } else if CFEqual(root, node) || [kAXGroupRole, kAXCellRole, "AXLink"].contains(role) {
                if AX.string(node, kAXSubroleAttribute) == "AXBlockQuote" || AX.string(node, "AXDOMTag")?.lowercased() == "blockquote" { break }
                stack.append(contentsOf: AX.children(node).reversed())
            }
        }
        guard !parts.isEmpty, mail || parts.count == 1 else { throw noMessage }
        return parts.joined(separator: "\n")
    }

    func selectedMail() async throws -> String {
        try await activate("com.apple.mail")
        guard let source = AX.focusedWindow(AX.app(app.pid)),
              let body = try unique(source, matching: { _, role in role == "AXWebArea" }) else { throw noMessage }
        let task = PIMTask(workflow: .inbox, origin: app, enabled: enabled)
        let result = try await task.scriptResult("""
        set chosenMessages to get selection
        if (count chosenMessages) is not 1 then return false
        set chosenMessage to item 1 of chosenMessages
        set plainBody to content of chosenMessage as text
        if (length of plainBody) > 2000 then set plainBody to text 1 thru 2000 of plainBody
        return (id of chosenMessage as text) & linefeed & plainBody
        """)
        try check()
        guard let front = AX.focusedWindow(AX.app(app.pid)), CFEqual(source, front),
              let split = result.firstIndex(of: "\n"), let id = Int(result[..<split]), id > 0 else { throw noMessage }
        // Only the visible prefix that also belongs to the selected message.
        let quote = #"(?im)^\s*(?:>|on\b.*wrote:|from:|[-_]{3,}|begin forwarded message:)"#
        func unquoted(_ raw: String) -> String {
            let end = raw.range(of: quote, options: .regularExpression)?.lowerBound ?? raw.endIndex
            return raw[..<end].split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        let selected = unquoted(String(result[result.index(after: split)...]))
        let visible = unquoted(try visibleBody(body, inside: body, mail: true))
        guard !visible.isEmpty, !selected.isEmpty, visible.hasPrefix(selected) || selected.hasPrefix(visible) else {
            throw noMessage
        }
        mailID = id
        return String(visible.prefix(selected.count))
    }

    func selectedBubble() throws -> String {
        try check()
        guard app.bundleId == "com.apple.MobileSMS", let window, let editor,
              let input = AX.frame(editor),
              let transcript = try unique(window, matching: { el, role in
                  guard [kAXTableRole, kAXListRole, kAXOutlineRole].contains(role),
                        let f = AX.frame(el), input.center.x >= f.x, input.center.x <= f.x + f.width else { return false }
                  return self.names(el).contains { ["messages", "chat history", "message list", "conversation transcript", "chat transcript"].contains($0) }
              }),
              let rows = (AX.attr(transcript, kAXSelectedRowsAttribute) ?? AX.attr(transcript, kAXSelectedChildrenAttribute)) as? [AXUIElement],
              rows.count == 1, let row = rows.first,
              let visible = (AX.attr(transcript, kAXVisibleRowsAttribute) ?? AX.attr(transcript, kAXVisibleChildrenAttribute)) as? [AXUIElement],
              visible.contains(where: { CFEqual($0, row) }) else { throw noMessage }
        replyRow = row
        return try visibleBody(row, inside: transcript, mail: false)
    }
}
