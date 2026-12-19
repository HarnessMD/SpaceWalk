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
    /// The target app's name from the system (`AppIdentity.name`, as NSRunningApplication
    /// reports it), never screen text.
    public let app: String
    /// What the step does, mapped by code from the action's type.
    public let actionKind: ConfirmationActionKind
    /// The step may borrow the user's mouse pointer. The card says so.
    public let mayMovePointer: Bool

    public init(id: UUID = UUID(), category: LockedCategory, reason: String, preview: String, origin: Origin, issuedAt: TimeInterval,
                app: String, actionKind: ConfirmationActionKind, mayMovePointer: Bool = false) {
        self.id = id; self.category = category; self.reason = reason; self.preview = preview
        self.origin = origin; self.issuedAt = issuedAt; self.app = app; self.actionKind = actionKind
        self.mayMovePointer = mayMovePointer
    }
}

/// The verb on the confirmation card. Mapped from the action's type only: no strings from the
/// model or the screen.
public enum ConfirmationActionKind: String, Sendable, Equatable, CaseIterable {
    case openApp, openLink, click, type, pressReturn, chooseMenuItem, other

    public init(_ action: Action) {
        switch action {
        case .openSite, .webSearch: self = .openLink
        case .clickElement: self = .click
        case .typeText: self = .type
        case .pressEnter: self = .pressReturn
        case .menuItem: self = .chooseMenuItem
        case .closeApp: self = .other
        case .openApp: self = .openApp
        case .workflow, .pim, .systemWorkflow, .openFolder, .openFile, .appleMusicSearch, .spotifySearch, .newNote, .takePhoto, .pressEscape, .scroll, .goBack: self = .other
        }
    }
}

/// The default until the confirmation card is wired: every locked action is refused.
public struct DenyingConfirmer: Confirmer {
    public init() {}
    public func confirm(_ request: ConfirmationRequest) async -> ConfirmationAnswer { .no }
}
