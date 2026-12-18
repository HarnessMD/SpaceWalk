import Foundation

public protocol MailResolving: Sendable {
    func prefersGmail(on screen: Observation) async -> Bool
}

enum MailRoute {
    case inbox, current, draft(ComposeRequest)

    static func match(_ raw: String) -> Self? {
        let words = StepCandidates.tokens(SpokenCommand.shortcut(raw)).joined(separator: " ")
        guard words.contains("mail") || words.contains("inbox") || words.contains("draft") else { return nil }
        if words.wholeMatch(of: /(?:(?:open|show|check|go to|switch to|launch|visit|pull up|bring up) )?(?:me )?(?:my |the )?(?:gmail|g mail|mail|email|inbox)(?: inbox| account| tab| in gmail)?/) != nil
            || words.wholeMatch(of: /(?:check|fetch|get|refresh|show) (?:for )?(?:my )?(?:new )?(?:email|mail|gmail|apple mail|messages in mail)(?: for updates)?/) != nil
            || PIMWorkflow.parse(raw)?.id == "mail.inbox" { return .inbox }
        if PIMWorkflow.parse(raw)?.id == "mail.send" ||
            words.wholeMatch(of: /send (?:this|the current) (?:email|mail|draft) in gmail/) != nil { return .current }
        // A request without a body opens a draft. It never sends a pre-existing message.
        if opensBlankDraft(words) {
            return .draft(.blankMail)
        }
        if let plan = ComposeRequest.match(raw), ["mail.compose", "gmail.compose"].contains(plan.id) {
            return .draft(plan)
        }
        if words.wholeMatch(of: /type (?:a |an )?(?:new )?(?:email|mail) (?:to|about|with|in|for) .+/) != nil,
           let plan = ComposeRequest.match(SpokenCommand.shortcut(raw).replacingOccurrences(of: #"(?i)^type\b"#, with: "write", options: .regularExpression)),
           plan.id == "mail.compose" || plan.id == "gmail.compose" { return .draft(plan) }
        return nil
    }

    private static func opensBlankDraft(_ words: String) -> Bool {
        words.wholeMatch(of: /(?:send|write|type|compose|draft|create|make|open|start) (?:me )?(?:a |an )?(?:new )?(?:mail|email|gmail|draft|email draft|mail draft)(?: in gmail| in mail| in apple mail)?/) != nil
    }

    /// Whether these rules take every word: opening the inbox, sending the open draft or opening a blank one. A draft with a
    /// recipient or a topic is not one of them, because its rule can leave words out.
    static func takesWhole(_ raw: String) -> Bool {
        if opensBlankDraft(StepCandidates.tokens(SpokenCommand.shortcut(raw)).joined(separator: " ")) { return true }
        return switch match(raw) { case .inbox, .current: true; default: false }
    }

    func workflow(gmail: Bool) -> PIMWorkflow {
        switch self {
        case .inbox: return gmail ? .compose(.blankMail.routed("gmail.inbox")) : .inbox
        case .current: return gmail ? .compose(.blankMail.routed("gmail.send")) : .send
        case .draft(let plan): return .compose(plan.routed(gmail ? "gmail.compose" : plan.id))
        }
    }
}

extension ComposeRequest {
    fileprivate static let blankMail = Self(id: "mail.compose", recipient: nil, subject: nil, literal: nil,
                                            instruction: nil, send: false, field: nil)

    fileprivate func routed(_ id: String) -> Self {
        Self(id: id, recipient: recipient, subject: subject, literal: literal, instruction: instruction,
             send: send && recipient != nil && (literal != nil || instruction != nil), field: field)
    }
}
