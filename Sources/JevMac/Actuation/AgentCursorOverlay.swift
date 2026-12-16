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
    }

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

    /// - Parameter onClear: the person clicked Clear on a paused cursor.
    public init(content: @escaping Content = AgentCursorOverlay.placeholder, onClear: @escaping @MainActor () -> Void = {}) {
        self.content = content; self.onClear = onClear
    }

    /// The side of the clickable Clear square, in points.
    public static let clearSide: CGFloat = 24

    /// Feed it every `SessionEvent`; it draws only `agentCursor`.
    public func handle(_ event: SessionEvent) {
        if case .agentCursor(let state) = event { apply(state) }
    }

    public func apply(_ state: AgentCursorState) {
        phase = state.phase
        if state.phase != .paused { clearPanel?.orderOut(nil) }
        guard state.phase != .hidden else {
            panels.values.forEach { $0.panel.orderOut(nil) }
            flight = nil
            return
        }
        var pausedAt: Date? = nil
        switch state.phase {
        case .acting, .typing:
            if let target = state.position {
                flight = state.travelMs > 0 && tip != nil
                    ? Flight(from: tip!, target: target, started: Date(), travelMs: state.travelMs)
                    : Flight(from: target, target: target, started: Date(), travelMs: 0)
                tip = target
            }
        case .paused: pausedAt = Date()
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

    /// Darrell's view measured its Clear button. Clickable only while paused, and only on the
    /// display that holds the frozen tip. (Show-me mode joins when it has a cursor phase.)
    func clearMoved(_ rect: CGRect?, display: CGDirectDisplayID, origin: ScreenPoint) {
        guard let rect, phase == .paused, let tip,
              CGDisplayBounds(display).contains(CGPoint(x: tip.x, y: tip.y)) else {
            if rect == nil || phase != .paused { clearPanel?.orderOut(nil) }
            return
        }
        let primary = NSScreen.screens.first?.frame.height ?? 0
        let panel = clearPanel ?? makeClearPanel()
        panel.setFrame(Self.clearPanelFrame(rect, displayOrigin: origin, primaryHeight: primary), display: true)
        panel.orderFrontRegardless()
        clearPanel = panel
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
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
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
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let host = NSHostingView(rootView: AnyView(EmptyView()))
        panel.contentView = host
        return (panel, host)
    }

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
