import AppKit

/// The display the user is on: the one with the pointer. `NSScreen.main` follows the keyboard focus,
/// which can be on another display than the one being looked at.
@MainActor
public enum UserScreen {
    public static var current: NSScreen? {
        let p = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(p, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens.first
    }

    /// Centers the window on the user's display, unless it is on that display already.
    public static func bring(_ window: NSWindow) {
        guard let screen = current, window.screen?.frame != screen.frame else { return }
        let area = screen.visibleFrame
        window.setFrameOrigin(NSPoint(x: area.midX - window.frame.width / 2, y: area.midY - window.frame.height / 2))
    }
}
