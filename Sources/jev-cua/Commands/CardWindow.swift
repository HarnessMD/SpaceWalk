import AppKit
import JevMac
import Observation
import SwiftUI

/// Darrell's confirmation card on screen (god's --panel card, item 2): its own nonactivating
/// panel just below the agent panel, above the cursor overlay, 470 pt wide and as tall as the
/// card. It is ordered in only while `CardConfirmer.card` is set, so it never sits empty over
/// the user's windows. The agent panel, its Stop button and its draft are left as they are.
@MainActor
final class CardWindow {
    private let cards: CardConfirmer
    private weak var anchor: NSWindow?
    private let window: NSPanel

    init(cards: CardConfirmer, below anchor: NSWindow) {
        self.cards = cards
        self.anchor = anchor
        let w = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 470, height: 300),
                        styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel],
                        backing: .buffered, defer: true)
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.isFloatingPanel = true
        w.level = NSWindow.Level(rawValue: AgentCursorOverlay.aboveLevelRawValue)
        w.isReleasedWhenClosed = false
        w.isMovableByWindowBackground = true
        window = w
        watch()
    }

    /// Re-armed after every change: `withObservationTracking` reports one change at a time.
    private func watch() {
        withObservationTracking { show(cards.card) } onChange: { [weak self] in
            Task { @MainActor in self?.watch() }
        }
    }

    private func show(_ card: ConfirmationCardModel?) {
        guard let card else { window.orderOut(nil); return }
        let host = NSHostingView(rootView: ConfirmationCard(request: card))
        window.contentView = host
        let size = host.fittingSize
        window.setContentSize(NSSize(width: 470, height: size.height))
        window.setFrameOrigin(origin(for: window.frame.size))
        window.orderFrontRegardless()
    }

    /// Centred under the agent panel, kept on its screen.
    private func origin(for size: NSSize) -> NSPoint {
        let screen = (anchor?.screen ?? NSScreen.main)?.visibleFrame ?? .zero
        let a = anchor?.frame ?? NSRect(x: screen.midX, y: screen.midY, width: 0, height: 0)
        var p = NSPoint(x: a.midX - size.width / 2, y: a.minY - 8 - size.height)
        p.x = min(max(p.x, screen.minX), screen.maxX - size.width)
        p.y = min(max(p.y, screen.minY), screen.maxY - size.height)
        return p
    }

    func close() { window.orderOut(nil) }
}
