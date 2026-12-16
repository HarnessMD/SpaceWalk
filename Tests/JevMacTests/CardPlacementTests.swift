import CoreGraphics
import Testing
@testable import JevMac

/// #82, Darrell's review: the card never covers the agent panel, even on an 800 pt screen with
/// the panel centred and a long transcript on the card.
struct CardPlacementTests {
    static let screen = CGRect(x: 0, y: 0, width: 1280, height: 800)
    /// The agent panel as TypedPanelUI opens it: 470 x 260, centred.
    static let centred = CGRect(x: 405, y: 270, width: 470, height: 260)

    static func apart(_ l: CardPlacement.Layout) -> Bool {
        !l.card.intersects(l.anchor) && screen.contains(l.card) && screen.contains(l.anchor)
    }

    @Test func aShortCardGoesBelowThePanelAndNothingMoves() {
        let l = CardPlacement.layout(cardHeight: 200, width: 470, anchor: Self.centred, visible: Self.screen)
        #expect(l.anchor == Self.centred)
        #expect(l.card.maxY == Self.centred.minY - CardPlacement.gap)
        #expect(!l.scrolls && Self.apart(l))
    }

    @Test func aCardTooTallForBelowGoesAbove() {
        let low = CGRect(x: 405, y: 100, width: 470, height: 260)
        let l = CardPlacement.layout(cardHeight: 300, width: 470, anchor: low, visible: Self.screen)
        #expect(l.anchor == low)
        #expect(l.card.minY == low.maxY + CardPlacement.gap)
        #expect(Self.apart(l))
    }

    @Test func onAn800PointScreenThePairMovesRatherThanOverlap() {
        let l = CardPlacement.layout(cardHeight: 400, width: 470, anchor: Self.centred, visible: Self.screen)
        #expect(l.anchor.maxY == Self.screen.maxY, "the panel docks at the top")
        #expect(l.card.height == 400 && !l.scrolls)
        #expect(Self.apart(l))
    }

    @Test func aLongTranscriptIsCappedAndScrolls() {
        let l = CardPlacement.layout(cardHeight: 2_000, width: 470, anchor: Self.centred, visible: Self.screen)
        #expect(l.scrolls)
        #expect(l.card.height == Self.screen.height - Self.centred.height - CardPlacement.gap)
        #expect(Self.apart(l))
    }

    @Test func aPanelHalfOffScreenIsBroughtBack() {
        let off = CGRect(x: 1_100, y: -50, width: 470, height: 260)
        let l = CardPlacement.layout(cardHeight: 200, width: 470, anchor: off, visible: Self.screen)
        #expect(Self.apart(l))
    }

    /// Darrell: a 260 pt panel on a 360 pt frame leaves 92 pt. The card takes exactly that and
    /// scrolls, rather than a 120 pt minimum that would cover the panel by 20 pt.
    @Test func aShortScreenCapsTheCardToTheRoomLeft() {
        let short = CGRect(x: 0, y: 0, width: 1280, height: 360)
        let l = CardPlacement.layout(cardHeight: 300, width: 470, anchor: Self.centred, visible: short)
        #expect(l.card.height == 92 && l.scrolls)
        #expect(!l.card.intersects(l.anchor) && short.contains(l.card) && short.contains(l.anchor))
    }
}
