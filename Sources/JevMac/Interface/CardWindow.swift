import AppKit
import Observation
import SwiftUI

/// Darrell's confirmation card on screen (god's --panel card, item 2): its own nonactivating
/// panel beside the agent panel, above the cursor overlay, 470 pt wide. `CardPlacement` keeps it
/// off the agent panel; a card too tall for the screen scrolls. The window exists only once a
/// card is shown, is ordered in only while `CardConfirmer.card` is set, and holds no view while
/// hidden, so a hidden window keeps no transcript.
@MainActor
public final class CardWindow {
    public static let width: CGFloat = 470
    private let cards: CardConfirmer
    private weak var anchor: NSWindow?
    private var window: NSPanel?
    private var closed = false
    /// How many cards were put on screen (tests: nothing shows after `close`).
    private(set) var shown = 0

    public init(cards: CardConfirmer, below anchor: NSWindow?) {
        self.cards = cards
        self.anchor = anchor
        watch()
    }

    /// Re-armed after every change: `withObservationTracking` reports one change at a time.
    /// A change queued before `close` finds it closed and does nothing.
    ///
    /// Only `cards.card` is read inside the tracking. With `show` in there too, a card that had to scroll
    /// changed its own scroll view, was shown a second time, and the first copy going away answered No.
    private func watch() {
        guard !closed else { return }
        let card = withObservationTracking { cards.card } onChange: { [weak self] in
            Task { @MainActor in self?.watch() }
        }
        show(card)
    }

    private func show(_ card: ConfirmationCardModel?) {
        guard !closed else { return }
        guard let card else { hide(); return }
        let fit = NSHostingView(rootView: ConfirmationCard(request: card).frame(width: Self.width)).fittingSize.height
        let screen = (anchor?.screen ?? NSScreen.main)?.visibleFrame ?? .zero
        let a = anchor?.frame ?? CGRect(x: screen.midX, y: screen.midY, width: 0, height: 0)
        let layout = CardPlacement.layout(cardHeight: fit, width: Self.width, anchor: a, visible: screen)
        if let anchor, layout.anchor.origin != anchor.frame.origin { anchor.setFrameOrigin(layout.anchor.origin) }
        let content: AnyView = layout.scrolls
            ? AnyView(ScrollView { ConfirmationCard(request: card) }.frame(width: Self.width, height: layout.card.height))
            : AnyView(ConfirmationCard(request: card).frame(width: Self.width))
        let w = window ?? Self.makeWindow()
        window = w
        w.contentView = NSHostingView(rootView: content)
        w.setContentSize(layout.card.size)
        w.setFrameOrigin(layout.card.origin)
        w.orderFrontRegardless()
        shown += 1
    }

    /// In front again. The card stays the same one: making it anew would answer No.
    public func bringToFront() { window?.orderFrontRegardless() }

    private func hide() {
        window?.orderOut(nil)
        window?.contentView = nil
    }

    /// Teardown: nothing shows again, a question still open is answered No, and so is any later one.
    public func close() {
        closed = true
        hide()
        cards.retire()
    }

    private static func makeWindow() -> NSPanel {
        let w = NSPanel(contentRect: NSRect(x: 0, y: 0, width: width, height: 300),
                        styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel],
                        backing: .buffered, defer: true)
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.isFloatingPanel = true
        w.level = NSWindow.Level(rawValue: AgentCursorOverlay.aboveLevelRawValue)
        w.isReleasedWhenClosed = false
        w.isMovableByWindowBackground = true
        return w
    }
}
