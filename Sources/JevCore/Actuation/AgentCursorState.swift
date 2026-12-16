import Foundation

/// What the separate agent cursor shows. The look is Darrell's (JevMac `AgentCursor`, MOTION.md);
/// this is only the state the runner drives. The agent cursor is drawn on an overlay and is never
/// the user's pointer.
public struct AgentCursorState: Sendable, Equatable {
    /// `clicked` plays the click ripple. The runner sends it only after the click was posted.
    public enum Phase: String, Sendable { case hidden, idle, acting, clicked, paused }
    public var phase: Phase
    /// The last place the agent acted or is about to act, in global top-left coordinates.
    public var position: ScreenPoint?
    /// For `acting`: how long the cursor takes to travel there. The runner waits this long plus
    /// the rest time before it acts. Zero means the step cannot wait: show the ring at the
    /// target at once instead of flying behind the action.
    public var travelMs: Int
    public init(_ phase: Phase, at position: ScreenPoint? = nil, travelMs: Int = 0) {
        self.phase = phase; self.position = position; self.travelMs = travelMs
    }
    public static let hidden = AgentCursorState(.hidden)
}

/// Receives agent cursor updates. JevMac's overlay window conforms; tests record.
public protocol AgentCursorDisplay: Sendable {
    func show(_ state: AgentCursorState) async
}

public actor RecordingCursorDisplay: AgentCursorDisplay {
    public private(set) var states: [AgentCursorState] = []
    public init() {}
    public func show(_ state: AgentCursorState) async { states.append(state) }
    public var last: AgentCursorState? { states.last }
}
