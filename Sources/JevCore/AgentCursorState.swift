import Foundation

/// What the separate agent cursor shows. It crosses the UI seam inside `SessionEvent.agentCursor`;
/// Darrell's `AgentCursor` view draws it (MOTION.md). It is never the user's pointer.
public struct AgentCursorState: Sendable, Equatable {
    /// `clicked` plays the click ripple and is sent only after the click was posted.
    /// `showing` points at a target and nothing is posted for it ("Look here").
    public enum Phase: String, Sendable { case hidden, idle, acting, typing, clicked, paused, showing }
    public var phase: Phase
    /// The target, or the last place the agent acted, in global top-left coordinates (points).
    public var position: ScreenPoint?
    /// For `acting`: how long the cursor takes to travel there. The executor waits this long plus
    /// the rest time before it acts. Zero means the step cannot wait: show the ring at the
    /// target at once instead of flying behind the action.
    public var travelMs: Int
    /// With acting, typing and showing: a verb and the target's visible name, "Click Export",
    /// "Type in Search". Built by code, never the model; at most `labelLimit` characters. Never
    /// an element id, `Action.summary`, typed text, or anything from a withheld element.
    public var label: String?
    public static let labelLimit = 40
    public init(_ phase: Phase, at position: ScreenPoint? = nil, travelMs: Int = 0, label: String? = nil) {
        self.phase = phase; self.position = position; self.travelMs = travelMs
        self.label = label.map { $0.count > Self.labelLimit ? String($0.prefix(Self.labelLimit - 1)) + "…" : $0 }
    }
    public static let hidden = AgentCursorState(.hidden)
}

/// A point on screen in global display coordinates: origin at the top left of the main display,
/// y grows downward (the CGEvent convention). Free of CoreGraphics so JevCore stays headless.
public struct ScreenPoint: Codable, Sendable, Equatable, Hashable {
    public var x: Double, y: Double
    public init(x: Double, y: Double) { self.x = x; self.y = y }
    public init(_ frame: Frame) { let c = frame.center; self.init(x: c.x, y: c.y) }
}

/// SpaceWalk is about to move the user's real pointer: which app, why and for about how long.
/// Sent at least a second before the first real-pointer event, so the UI can show the banner.
public struct PointerBorrow: Sendable, Equatable {
    public var app: String
    public var why: String
    public var expectedMs: Int
    public init(app: String, why: String, expectedMs: Int) { self.app = app; self.why = why; self.expectedMs = expectedMs }
}
