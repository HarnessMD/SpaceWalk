import AppKit
import JevCore
import SwiftUI

/// The separate agent cursor surface: one full-display, click-through, non-activating panel per
/// display, so a flight can arc across the screen and a label is never clipped. It is never the
/// user's pointer. It listens to `SessionEvent.agentCursor` (the UI seam) and hosts Darrell's
/// `AgentCursor` view, which gets the whole flight in display-local coordinates.
@MainActor
public final class AgentCursorOverlay {
    /// One global flight: from the last tip to the target, started at a time, lasting travelMs.
    public struct Flight: Equatable, Sendable {
        public var from: ScreenPoint
        public var target: ScreenPoint
        public var started: Date
        public var travelMs: Int

        /// Where the tip is at a moment on a straight line at an even speed: the default
        /// `Sampler`. Darrell's eased arc replaces it through the init.
        public func position(at t: Date) -> ScreenPoint {
            guard travelMs > 0 else { return target }
            let k = min(1, max(0, t.timeIntervalSince(started) * 1000 / Double(travelMs)))
            return ScreenPoint(x: from.x + (target.x - from.x) * k, y: from.y + (target.y - from.y) * k)
        }
    }

    /// Where a flight starts when no cursor is drawn: beside the user's pointer (design 02,
    /// "Following": 35 pt right, 25 pt below).
    public nonisolated static let followOffset = ScreenPoint(x: 35, y: 25)

    /// What one display's view draws. Points are global top-left; `local` turns one into this
    /// display's own top-left coordinates.
    public struct Frame: Sendable {
        public var state: AgentCursorState
        /// The flight in progress, or the last one. On pause it stays as it was, with `pausedAt`
        /// set, so the view freezes the tip it sampled at that moment rather than jumping.
        public var flight: Flight?
        public var pausedAt: Date?
        /// This display's origin in global top-left coordinates.
        public var displayOrigin: ScreenPoint
        /// The view reports where its Clear button (the label's trailing x) is drawn, in this
        /// display's top-left points, and nil when it disappears. The overlay puts the only
        /// clickable part there; everything else stays click-through.
        public var reportClear: @MainActor @Sendable (CGRect?) -> Void
        public func local(_ p: ScreenPoint) -> CGPoint { AgentCursorOverlay.local(p, displayOrigin: displayOrigin) }
    }

    public typealias Content = @MainActor (Frame) -> AnyView
    private let content: Content
    private let onClear: @MainActor () -> Void
    private var panels: [CGDirectDisplayID: (panel: NSPanel, host: NSHostingView<AnyView>)] = [:]
    private var flight: Flight?
    private var tip: ScreenPoint?
    private var phase: AgentCursorState.Phase = .hidden
    private var clearPanel: NSPanel?
    private var clear = ClearTracker()
    private var closed = false

    /// - Parameter onClear: the person clicked Clear on a paused cursor.
    /// Where a flight's tip is at a moment. One function owns the path for drawing and for
    /// freezing on pause, so the frozen tip and the next flight's start match what was drawn.
    /// Darrell's view passes its eased arc (with Reduce Motion); the default is a straight line.
    public typealias Sampler = @MainActor @Sendable (Flight, Date) -> ScreenPoint
    private let sampler: Sampler

    public init(content: @escaping Content = AgentCursorOverlay.placeholder, onClear: @escaping @MainActor () -> Void = {},
                sampler: @escaping Sampler = { flight, t in flight.position(at: t) }) {
        self.content = content; self.onClear = onClear; self.sampler = sampler
    }

    /// The side of the clickable Clear square, in points.
    public nonisolated static let clearSide: CGFloat = 24

    /// Feed it every `SessionEvent`; it draws only `agentCursor`.
    public func handle(_ event: SessionEvent) {
        if case .agentCursor(let state) = event { apply(state) }
    }

    /// Quitting: nothing is drawn again, whatever event comes late.
    public func close() {
        apply(AgentCursorState(phase: .hidden))
        closed = true
    }

    public func apply(_ state: AgentCursorState, pointer: ScreenPoint? = AgentCursorOverlay.userPointer()) {
        guard !closed else { return }
        phase = state.phase
        if !ClearTracker.clickable(state.phase) { clear.reset(); clearPanel?.orderOut(nil) }
        // Hidden and idle draw nothing (idle hides, Darrell's ui/showing). The next flight starts
        // beside the user's pointer, not at a stale target.
        guard state.phase != .hidden, state.phase != .idle else {
            panels.values.forEach { $0.panel.orderOut(nil) }
            flight = nil
            tip = nil
            return
        }
        var pausedAt: Date? = nil
        switch state.phase {
        case .acting, .typing, .showing:
            if let target = state.position {
                let start = Self.flightStart(tip: tip, pointer: pointer) ?? target
                flight = state.travelMs > 0
                    ? Flight(from: start, target: target, started: Date(), travelMs: state.travelMs)
                    : Flight(from: target, target: target, started: Date(), travelMs: 0)
                tip = target
            } else {
                // No position (the target app is behind another window): nothing is drawn, and
                // the next flight starts beside the user's pointer, not at a hidden old tip.
                flight = nil
                tip = nil
            }
        case .paused:
            // Freeze where the tip is drawn now; the next flight starts there.
            let now = Date()
            pausedAt = now
            if let f = flight { tip = sampler(f, now) }
        default: if let p = state.position { tip = p }
        }
        let screens = NSScreen.screens.compactMap { s -> (CGDirectDisplayID, NSScreen)? in
            (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map { (CGDirectDisplayID($0.uint32Value), s) }
        }
        for (id, gone) in panels where !screens.contains(where: { $0.0 == id }) { gone.panel.orderOut(nil); panels[id] = nil }
        for (id, screen) in screens {
            let bounds = CGDisplayBounds(id)
            let origin = ScreenPoint(x: bounds.origin.x, y: bounds.origin.y)
            let frame = Frame(state: state, flight: flight, pausedAt: pausedAt, displayOrigin: origin,
                              reportClear: { [weak self] rect in self?.clearMoved(rect, display: id, origin: origin) })
            let entry = panels[id] ?? makePanel(screen)
            entry.host.rootView = content(frame)
            entry.panel.setFrame(screen.frame, display: true)
            entry.panel.orderFrontRegardless()
            panels[id] = entry
        }
    }

    /// Darrell's view measured its Clear button. Clickable while paused or showing, on the
    /// display whose view reported it (the one holding the sampled tip, which after a
    /// mid-flight pause need not be the destination's).
    func clearMoved(_ rect: CGRect?, display: CGDirectDisplayID, origin: ScreenPoint) {
        switch clear.report(rect, display: display, phase: phase) {
        case .ignore: return
        case .hide: clearPanel?.orderOut(nil)
        case .show(let rect):
            let primary = NSScreen.screens.first?.frame.height ?? 0
            let panel = clearPanel ?? makeClearPanel()
            panel.setFrame(Self.clearPanelFrame(rect, displayOrigin: origin, primaryHeight: primary), display: true)
            panel.orderFrontRegardless()
            clearPanel = panel
        }
    }

    /// A display-local top-left rect to the AppKit frame (global, bottom-left) of a
    /// `clearSide` square centred on it.
    public nonisolated static func clearPanelFrame(_ rect: CGRect, displayOrigin: ScreenPoint, primaryHeight: CGFloat) -> CGRect {
        let midX = displayOrigin.x + rect.midX, midYTop = displayOrigin.y + rect.midY
        return CGRect(x: midX - clearSide / 2, y: primaryHeight - midYTop - clearSide / 2, width: clearSide, height: clearSide)
    }

    private func makeClearPanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.level = NSWindow.Level(rawValue: Self.aboveLevelRawValue)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let onClear = self.onClear
        panel.contentView = ClearHitView { onClear() }
        return panel
    }

    private func makePanel(_ screen: NSScreen) -> (panel: NSPanel, host: NSHostingView<AnyView>) {
        let panel = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = Self.level
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let host = NSHostingView(rootView: AnyView(EmptyView()))
        panel.contentView = host
        return (panel, host)
    }

    /// The drawn tip if there is one, else beside the user's pointer.
    public nonisolated static func flightStart(tip: ScreenPoint?, pointer: ScreenPoint?) -> ScreenPoint? {
        tip ?? pointer.map { ScreenPoint(x: $0.x + followOffset.x, y: $0.y + followOffset.y) }
    }

    /// The user's pointer in global top-left coordinates.
    public static func userPointer() -> ScreenPoint? {
        CGEvent(source: nil).map { ScreenPoint(x: $0.location.x, y: $0.location.y) }
    }

    /// Just above open menus (`popUpMenu` + 1), so the cursor can point at a menu title or an
    /// item in an open or context menu. The pill, badges, the Clear square and the confirmation
    /// card sit above it, at `popUpMenu` + 2 (`aboveLevelRawValue`).
    public nonisolated static let levelRawValue = Int(CGWindowLevelForKey(.popUpMenuWindow)) + 1
    public nonisolated static let aboveLevelRawValue = levelRawValue + 1
    static var level: NSWindow.Level { NSWindow.Level(rawValue: levelRawValue) }

    /// Global top-left coordinates (CGEvent) to a display's own top-left coordinates.
    public nonisolated static func local(_ p: ScreenPoint, displayOrigin: ScreenPoint) -> CGPoint {
        CGPoint(x: p.x - displayOrigin.x, y: p.y - displayOrigin.y)
    }

    /// A plain ring at the target until Darrell's view is wired in.
    public static let placeholder: Content = { frame in
        guard let p = frame.state.position else { return AnyView(EmptyView()) }
        return AnyView(
            ZStack(alignment: .topLeading) {
                Color.clear
                Circle()
                    .strokeBorder(frame.state.phase == .paused ? Color.orange : Color.accentColor, lineWidth: 3)
                    .frame(width: 22, height: 22)
                    .position(frame.local(p))
            }
        )
    }
}

/// The clickable square over the label's x. It draws nothing: Darrell's view draws the x.
final class ClearHitView: NSView {
    private let action: @MainActor () -> Void
    init(action: @escaping @MainActor () -> Void) { self.action = action; super.init(frame: .zero) }
    required init?(coder: NSCoder) { nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { action() }
    }
    override func mouseDown(with event: NSEvent) {}
}

/// Which display owns the Clear square. A display's view reports its x rect, or nil when the
/// x disappears; a late nil from the display that no longer owns it is ignored.
struct ClearTracker: Equatable {
    enum Step: Equatable { case show(CGRect), hide, ignore }
    private(set) var owner: CGDirectDisplayID?

    static func clickable(_ phase: AgentCursorState.Phase) -> Bool { phase == .paused || phase == .showing }

    mutating func report(_ rect: CGRect?, display: CGDirectDisplayID, phase: AgentCursorState.Phase) -> Step {
        guard Self.clickable(phase) else { owner = nil; return .hide }
        if let rect { owner = display; return .show(rect) }
        guard owner == display else { return .ignore }
        owner = nil
        return .hide
    }

    mutating func reset() { owner = nil }
}
