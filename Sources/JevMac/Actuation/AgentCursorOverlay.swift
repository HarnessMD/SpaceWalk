import AppKit
import JevCore
import SwiftUI

/// The separate agent cursor: a small click-through panel above every window that shows where the
/// agent acts. It is never the user's pointer. It listens to `SessionEvent.agentCursor`. The look is Darrell's: pass his view as `content`;
/// the default is a plain placeholder.
@MainActor
public final class AgentCursorOverlay {
    public typealias Content = @MainActor (AgentCursorState) -> AnyView
    public static let size = CGSize(width: 48, height: 48)
    private let panel: NSPanel
    private let content: Content

    public init(content: @escaping Content = AgentCursorOverlay.placeholder) {
        self.content = content
        panel = NSPanel(contentRect: CGRect(origin: .zero, size: Self.size), styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    }

    public func apply(_ state: AgentCursorState) {
        guard state.phase != .hidden, let p = state.position else { panel.orderOut(nil); return }
        panel.contentView = NSHostingView(rootView: content(state))
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        panel.setFrameOrigin(Self.frameOrigin(for: p, size: Self.size, primaryHeight: primaryHeight))
        panel.orderFrontRegardless()
    }

    /// Global top-left coordinates (CGEvent) to the AppKit bottom-left origin of the panel, with
    /// the cursor's tip at the panel's top-left corner.
    public nonisolated static func frameOrigin(for p: ScreenPoint, size: CGSize, primaryHeight: Double) -> CGPoint {
        CGPoint(x: p.x, y: primaryHeight - p.y - size.height)
    }

    public static let placeholder: Content = { state in
        AnyView(
            Circle()
                .strokeBorder(state.phase == .paused ? Color.orange : Color.accentColor, lineWidth: 3)
                .frame(width: 22, height: 22)
                .frame(width: AgentCursorOverlay.size.width, height: AgentCursorOverlay.size.height, alignment: .topLeading)
        )
    }
}

extension AgentCursorOverlay {
    /// Feed it every `SessionEvent` (the UI seam); it draws only `agentCursor`.
    public func handle(_ event: SessionEvent) {
        if case .agentCursor(let state) = event { apply(state) }
    }
}
