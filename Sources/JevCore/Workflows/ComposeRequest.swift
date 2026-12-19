import Foundation

/// An instruction can authorize writing, but model output can never choose a target or send.
public struct ComposeRequest: Codable, Equatable, Sendable {
    public let id: String
    public let recipient: String?
    public let subject: String?
    public let literal: String?
    public let instruction: String?
    public let send: Bool
    public let field: String?
    public var target: String { id == "gmail.inbox" || id == "gmail.send" ? "Gmail" : WritingCatalog.targets[id] ?? "" }
    public var selection: Bool { ["edit.summary", "edit.rewrite", "edit.translate"].contains(id) }
    public var forward: Bool { id.hasSuffix(".forward") }
    public var reply: Bool { id.hasSuffix(".respond") }
    public var mail: Bool { ["Gmail", "Outlook", "Mail"].contains(target) }

    // A catalog hint alone cannot authorize reading a private message.
    public var needsReplyText: Bool {
        guard let instruction, id == "mail.respond" || id == "msg.respond" else { return false }
        let command = instruction.prefix(upTo: instruction.range(of: #"(?i)\s+(?:saying|body|about|regarding|asking|with a note)\b"#, options: .regularExpression)?.lowerBound ?? instruction.endIndex)
        return command.range(of: #"(?i)\b(reply|response)\b"#, options: .regularExpression) != nil
            && Self.match(instruction)?.id == id
    }

    /// No general selection access, even when writing to the matching destination.
    public func matchesPrivateDestination(in bundle: String) -> Bool {
        !selection && (((target == "Mail" || id == "gmail.inbox" || (id == "gmail.compose" && instruction == nil)) && bundle == "com.apple.mail")
            || (target == "Messages" && bundle == "com.apple.MobileSMS"))
    }

    /// Only navigation to an inbox or a new editor is independent of the current screen.
    public var opensMail: Bool {
        mail && !reply && !forward && !selection && id != "gmail.send"
    }

    public func canStart(on screen: Observation) -> Bool {
        if opensMail { return screen.app.pid > 0 && screen.app.bundleId != Config.lockScreenBundleId }
        guard !screen.unavailable, !target.isEmpty else { return false }
        guard screen.localOnly else { return true }
        return matchesPrivateDestination(in: screen.app.bundleId) && !screen.blackedOut
            && screen.focusedField?.secure != true && !screen.elements.contains(where: \.secure)
            && !screen.offscreen.contains(where: \.secure) && !screen.withheld.contains(where: \.secure)
    }

    public var steps: [String] {
        if id == "gmail.inbox" { return ["Open Gmail"] }
        if id == "gmail.send" { return ["Send the current Gmail draft"] }
        var list = [forward ? "Prepare forward" : reply ? "Prepare reply" : mail ? "Open draft" : "Check editor"]
        if recipient != nil { list.append("Fill recipient") }
        if subject != nil { list.append("Fill subject") }
        if instruction != nil { list.append("Write text") }
        if literal != nil { list.append("Insert dictated text") }
        if send { list.append("Send") }
        return list
    }

    public static func match(_ raw: String, hint: String? = nil) -> Self? {
        let text = SpokenCommand.literalRequest(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        // A target or a verb inside dictated copy or an email address has no authority.
        let whole = text.lowercased()
        guard hint != nil || whole.range(of: #"\b(?:reply|response|draft|forward|update|compose|mail|email|gmail|outlook|write|rewrite|rephrase|summari[sz]e|summary|shorten|translate|paragraph|answer|generate)\b"#, options: .regularExpression) != nil else { return nil }
        let boundary = whole.range(of: #"\s+(?:saying|that says|body|about|regarding|asking|with a note)\b"#, options: .regularExpression)
        var key = String(whole[..<(boundary?.lowerBound ?? whole.endIndex)])
            .replacingOccurrences(of: #"\S+@\S+"#, with: "recipient", options: .regularExpression)
        if boundary != nil, let suffix = whole.range(of: #"\s+(?:in|on) (?:gmail|outlook|apple mail|google docs|notes|slack|messages)[.?!]?$"#, options: .regularExpression),
           !whole.contains(" saying "), !whole.contains(" body "), !whole.contains(" that says ") { key += String(whole[suffix]) }
        func has(_ pattern: String) -> Bool { key.range(of: pattern, options: .regularExpression) != nil }
        func capture(_ pattern: String) -> String? {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]),
                  let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let r = Range(m.range(at: 1), in: text) else { return nil }
            return String(text[r]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !text.isEmpty, !(key.hasPrefix("send ") && PIMWorkflow.parse(text)?.id == "mail.send"), !has(#"^(type|dictate|take dictation|search|find|read|delete|close)\b"#) else { return nil }
        let action = #"^(?:(?:in |on )?(?:gmail|outlook|apple mail|mail|slack|messages|notes|google docs|here)[, ]+)?(?:write|draft|create|make|compose|send|forward|reply|start|open|generate|new)\b"#
        var id: String
        if has(#"^(summari[sz]e|shorten|selection make summary)\b"#), has(#"\b(selection|selected|this|highlighted)\b"#) { id = "edit.summary" }
        else if has(#"^translate\b.*\b(selection|selected|this|highlighted)\b"#) { id = "edit.translate" }
        else if has(#"^(rewrite|rephrase|make this paragraph)\b.*"#), has(#"\b(selection|selected|this|highlighted)\b"#) { id = "edit.rewrite" }
        else if has(#"^(fill|write|generate)\b.*\banswer\b"#), has(#"\b(field|box)\b"#) { id = "web.answer" }
        else if has(action), has(#"\b(slack|messages)\b"#), has(#"\b(reply|update|response)\b"#) {
            id = has(#"\bmessages\b"#) ? "msg.respond" : has(#"\bupdate\b"#) ? "slack.compose" : "slack.respond"
        } else if has(action), has(#"\b(email|mail|gmail|outlook|e-mail)\b"#), has(#"\b(draft|compose|write|new|reply|forward|send|create|make)\b"#),
                  !has(#"^(?:open|send) (?:this|the|current|my) (?:email|mail|draft)\b"#) {
            let app = has(#"\bgmail\b"#) ? "gmail" : has(#"\boutlook\b"#) ? "outlook" : "mail"
            let kind = has(#"\bforward\b"#) ? "forward" : has(#"\breply\b"#) ? "respond" : "compose"
            id = app + "." + kind
        } else if has(action), has(#"\b(paragraph|intro|introduction|essay|poem|description|short note|note in notes)\b"#) {
            id = has(#"\bgoogle docs\b"#) ? "docs.compose" : has(#"\bnotes\b"#) ? "note.compose" : "edit.compose"
        } else if let hint, WritingCatalog.targets[hint] != nil,
                  has(#"\b(write|draft|generate|translate|rewrite|summari[sz]e|rephrase|revise|make)\b"#),
                  !hint.hasPrefix("edit.") || has(#"\b(selection|selected|this|highlighted)\b"#) { id = hint }
        else { return nil }
        guard let target = WritingCatalog.targets[id] else { return nil }
        let mail = ["Mail", "Gmail", "Outlook"].contains(target)
        let person = mail && !id.hasSuffix(".respond") && has(#"\bto\s"#) ? capture(#"\bto\s+(.+?)(?=\s+(?:(?:with (?:the )?)?subject|titled|about|saying|body|with|add|in|on|asking|regarding|and|please)\b|[.?!]?$)"#) : nil
        let subject = mail && (has(#"\b(subject|titled)\b"#) || boundary.map({ [" about", " regarding"].contains(String(whole[$0])) }) == true) ? capture(#"\b(?:subject(?: line)?|titled|about|regarding)[: ]+(.+?)(?=\s+(?:saying|body|with body|in gmail|in outlook|in apple mail|and send)\b|[.?!]?$)"#) : nil
        let literal = mail || id.hasPrefix("slack.") || id.hasPrefix("msg.") ? capture(#"\b(?:saying|body|that says)[: ]+(.+)$"#) : nil
        let field = id == "web.answer" ? capture(#"\b(?:in |fill )(?:the )?([\w -]+?) (?:field|box)\b"#) : nil
        let send = hint == nil && has(#"^send\s"#) && !has(#"\b(?:if|unless|later|tomorrow|tonight|schedule)\b"#) && !has(#"\b(draft|do not send|don.t send|without sending)\b"#)
            && (mail || id.hasPrefix("slack.") || id.hasPrefix("msg."))
        let blank = mail && id.hasSuffix(".compose") && whole.range(of: #"\b(about|regarding|asking|explaining|thank\w*|requesting|inviting|apolog\w*|telling|introducing|congratulat\w*|reminding|subject|titled|for)\b"#, options: .regularExpression) == nil
        // Leave address resolution local. Only a writing instruction and an explicit selection can leave.
        let prompt = person.map { text.replacingOccurrences(of: $0, with: "the recipient") } ?? text
        return Self(id: id, recipient: person, subject: subject, literal: literal,
                    instruction: blank || literal != nil ? nil : prompt, send: send, field: field)
    }
}
