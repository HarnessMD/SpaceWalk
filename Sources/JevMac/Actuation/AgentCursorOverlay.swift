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
        public func local(_ p: ScreenPoint) -> CGPoint { AgentCursorOverlay.local(p, displayOrigin: displayOrigin) }
    }

    public typealias Content = @MainActor (Frame) -> AnyView
    private let content: Content
    private var panels: [CGDirectDisplayID: (panel: NSPanel, host: NSHostingView<AnyView>)] = [:]
    private var flight: Flight?
    private var tip: ScreenPoint?

    public init(content: @escaping Content = AgentCursorOverlay.placeholder) { self.content = content }

    /// Feed it every `SessionEvent`; it draws only `agentCursor`.
    public func handle(_ event: SessionEvent) {
        if case .agentCursor(let state) = event { apply(state) }
    }

    public func apply(_ state: AgentCursorState) {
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
            let frame = Frame(state: state, flight: flight, pausedAt: pausedAt,
                              displayOrigin: ScreenPoint(x: bounds.origin.x, y: bounds.origin.y))
            let entry = panels[id] ?? makePanel(screen)
            entry.host.rootView = content(frame)
            entry.panel.setFrame(screen.frame, display: true)
            entry.panel.orderFrontRegardless()
            panels[id] = entry
        }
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
