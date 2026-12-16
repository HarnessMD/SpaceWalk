import Foundation

/// The confirmation seam (docs/SEAMS.md, Kevin's decision on #14). The runner asks; Darrell's
/// card (JevMac `ConfirmationCardModel`) shows the request and answers. The default refuses all.
public protocol Confirmer: Sendable {
    func confirm(_ request: ConfirmationRequest) async -> ConfirmationAnswer
}

public enum ConfirmationAnswer: String, Codable, Sendable { case yes, no, timedOut }

/// One question to the user. Everything on it comes from code and the locked list, never from
/// model text, so a card can only ever approve the step it was issued for.
public struct ConfirmationRequest: Sendable, Equatable, Identifiable {
    /// Where the action's content comes from, for the card's origin line.
    public enum Origin: Sendable, Equatable {
        /// The user's own words. `span` is `SpanCandidate.range`: a token range into
        /// `Transcript.tokens(raw)` of the unconsumed transcript for that intent epoch. The card
        /// turns it into character offsets against that same text. Text with no span is not
        /// the user's words: the runner refuses such a step and never asks.
        case userWords(text: String, span: Range<Int>)
        /// Something on screen, in this app.
        case screen(app: String)
    }

    /// The runner accepts one answer per id and ignores answers for expired, stale or
    /// already-answered ids.
    public let id: UUID
    /// From the gate's locked list, never from model text.
    public let category: LockedCategory
    public let reason: String
    /// The exact text that will be typed or sent, or the control's label for a click.
    public let preview: String
    public let origin: Origin
    /// Monotonic seconds (`Mono.now()`). The deadline (30 s) is the runner's, not the view's.
    public let issuedAt: TimeInterval

    public init(id: UUID = UUID(), category: LockedCategory, reason: String, preview: String, origin: Origin, issuedAt: TimeInterval) {
        self.id = id; self.category = category; self.reason = reason; self.preview = preview
        self.origin = origin; self.issuedAt = issuedAt
    }
}

/// The default until the confirmation card is wired: every locked action is refused.
public struct DenyingConfirmer: Confirmer {
    public init() {}
    public func confirm(_ request: ConfirmationRequest) async -> ConfirmationAnswer { .no }
}
