import CoreGraphics

/// Where the confirmation card goes beside the agent panel (#82, Darrell's review). The card
/// never covers the panel or its controls:
/// 1. below the panel when it fits;
/// 2. else above it;
/// 3. else the pair moves: the panel docks at the top of the visible frame, the card under it.
/// A card taller than the room left beside the panel is capped to that room and scrolls. Only a
/// visible frame shorter than the panel itself leaves no room; then the card gets
/// `minimumHeight` and may cover the panel.
public enum CardPlacement {
    public struct Layout: Equatable, Sendable {
        public var card: CGRect
        /// The panel's frame, moved only in case 3 (and kept on screen).
        public var anchor: CGRect
        /// The card's content is taller than `card` and scrolls.
        public var scrolls: Bool
    }

    public static let gap: CGFloat = 8
    /// The card's height when the visible frame leaves no room beside the panel at all.
    public static let minimumHeight: CGFloat = 120

    public static func layout(cardHeight: CGFloat, width: CGFloat, anchor: CGRect, visible v: CGRect) -> Layout {
        var a = anchor
        a.origin.x = clamp(a.minX, v.minX, v.maxX - a.width)
        a.origin.y = clamp(a.minY, v.minY, v.maxY - a.height)
        let room = v.height - a.height - gap
        let cap = room > 0 ? room : minimumHeight
        let h = min(cardHeight, cap)
        let x = clamp(a.midX - width / 2, v.minX, v.maxX - width)
        let scrolls = cardHeight > h
        if a.minY - gap - h >= v.minY {
            return Layout(card: CGRect(x: x, y: a.minY - gap - h, width: width, height: h), anchor: a, scrolls: scrolls)
        }
        if a.maxY + gap + h <= v.maxY {
            return Layout(card: CGRect(x: x, y: a.maxY + gap, width: width, height: h), anchor: a, scrolls: scrolls)
        }
        a.origin.y = v.maxY - a.height
        let y = max(a.minY - gap - h, v.minY)
        return Layout(card: CGRect(x: x, y: y, width: width, height: h), anchor: a, scrolls: scrolls)
    }

    private static func clamp(_ x: CGFloat, _ lo: CGFloat, _ hi: CGFloat) -> CGFloat { max(lo, min(x, hi)) }
}
