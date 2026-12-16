import Foundation

/// One input event seen on the system, as the input monitor (JevMac) reports it. `isOurs` is true
/// only when the event carries SpaceWalk's tag; everything else is the user.
public struct InputObservation: Sendable, Equatable {
    public enum Kind: String, Sendable { case mouseMove, mouseDown, mouseUp, keyDown, keyUp, flagsChanged, scroll, other }
    public var kind: Kind
    public var key: Key?
    public var modifiers: Modifiers
    public var isOurs: Bool
    public init(_ kind: Kind, key: Key? = nil, modifiers: Modifiers = [], isOurs: Bool = false) {
        self.kind = kind; self.key = key; self.modifiers = modifiers; self.isOurs = isOurs
    }

    /// Input that means the user has taken over. Releases (mouse up, key up) and unknown events
    /// do not count on their own: a press always comes first.
    public var isUserTakeover: Bool {
        guard !isOurs else { return false }
        switch kind {
        case .mouseMove, .mouseDown, .keyDown, .flagsChanged, .scroll: return true
        case .mouseUp, .keyUp, .other: return false
        }
    }
}

/// The kill switch: a hotkey, or Esc pressed twice in quick succession. It stops the task, not
/// just the queue, and only an explicit Resume starts acting again. Pure state: the clock is passed in.
public struct KillSwitch: Sendable {
    public var hotkey: KeyCombo
    public var doubleEscWindow: Double
    private var lastEscAt: Double?

    /// Default hotkey ctrl+opt+cmd+period, chosen to be hard to hit by accident and free in
    /// standard Mac apps. The Stop button calls the runner directly.
    public init(hotkey: KeyCombo = .char(".", [.control, .option, .command]), doubleEscWindow: Double = 0.6) {
        self.hotkey = hotkey; self.doubleEscWindow = doubleEscWindow
    }

    /// True when this observation trips the switch. Our own events never do.
    public mutating func trips(_ o: InputObservation, at now: Double) -> Bool {
        guard !o.isOurs, o.kind == .keyDown, let key = o.key else { return false }
        if key == hotkey.key, o.modifiers == hotkey.modifiers { lastEscAt = nil; return true }
        guard key == .named(.escape) else { lastEscAt = nil; return false }
        if let last = lastEscAt, now - last <= doubleEscWindow { lastEscAt = nil; return true }
        lastEscAt = now
        return false
    }
}
