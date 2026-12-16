import Foundation

/// One input event seen on the system, as the input monitor (JevMac) reports it. `isOurs` is true
/// only when the event carries SpaceWalk's tag; everything else is the user.
public struct InputObservation: Sendable, Equatable {
    /// `appActivated`: an app came to the front (Cmd-Tab, a Dock click); `targetPid` is that app.
    public enum Kind: String, Sendable { case mouseMove, mouseDown, mouseUp, keyDown, keyUp, flagsChanged, scroll, appActivated, other }
    public var kind: Kind
    public var key: Key?
    public var modifiers: Modifiers
    public var isOurs: Bool
    /// The process the input goes to: the app under a click or scroll, the frontmost app for a
    /// key. Nil when the monitor could not tell.
    public var targetPid: Int32?
    /// Where a mouse event happened, global top-left points.
    public var location: ScreenPoint?
    public init(_ kind: Kind, key: Key? = nil, modifiers: Modifiers = [], isOurs: Bool = false, targetPid: Int32? = nil,
                location: ScreenPoint? = nil) {
        self.kind = kind; self.key = key; self.modifiers = modifiers; self.isOurs = isOurs; self.targetPid = targetPid
        self.location = location
    }

    /// The takeover rule (god, 2026-12-16, adopting Pam's design rule):
    /// - Drive mode, while the pointer is borrowed: any user input cancels.
    /// - Background mode: mouse moves never cancel. A click, key, modifier or scroll cancels only
    ///   when it goes to the agent's target app (by pid), and so does that app coming to the
    ///   front because of the user. If either pid is unknown, it cancels.
    /// - Esc twice and the kill-switch hotkey stop everything in every mode (`KillSwitch`).
    public func cancels(targetApp: Int32?, pointerBorrowed: Bool) -> Bool {
        guard isUserTakeover else { return false }
        if pointerBorrowed { return true }
        if kind == .mouseMove { return false }
        guard let targetApp, let targetPid else { return true }
        return targetApp == targetPid
    }

    /// Input that means the user has taken over. Releases (mouse up, key up) and unknown events
    /// do not count on their own: a press always comes first.
    public var isUserTakeover: Bool {
        guard !isOurs else { return false }
        switch kind {
        case .mouseMove, .mouseDown, .keyDown, .flagsChanged, .scroll, .appActivated: return true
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
