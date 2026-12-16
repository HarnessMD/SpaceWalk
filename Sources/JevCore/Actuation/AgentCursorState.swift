import Foundation

/// What the separate agent cursor shows. The look is Darrell's (JevMac `AgentCursor`, MOTION.md);
/// this is only the state the runner drives. The agent cursor is drawn on an overlay and is never
/// the user's pointer.
public struct AgentCursorState: Sendable, Equatable {
    public enum Phase: String, Sendable { case hidden, idle, acting, paused }
    public var phase: Phase
    /// The last place the agent acted or is about to act, in global top-left coordinates.
    public var position: ScreenPoint?
    public init(_ phase: Phase, at position: ScreenPoint? = nil) { self.phase = phase; self.position = position }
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
