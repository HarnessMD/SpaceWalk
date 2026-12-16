import Foundation

/// A point on screen in global display coordinates: origin at the top left of the main display,
/// y grows downward (the CGEvent convention). Kept free of CoreGraphics so JevCore stays headless.
public struct ScreenPoint: Codable, Sendable, Equatable, Hashable {
    public var x: Double, y: Double
    public init(x: Double, y: Double) { self.x = x; self.y = y }
    public init(_ frame: Frame) { let c = frame.center; self.init(x: c.x, y: c.y) }
}

/// Modifier keys. The gate always judges the full set in force for a key press: the ones the
/// action names plus every one the agent is still holding (Freefall B1).
public struct Modifiers: OptionSet, Codable, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let command = Modifiers(rawValue: 1 << 0)
    public static let shift = Modifiers(rawValue: 1 << 1)
    public static let option = Modifiers(rawValue: 1 << 2)
    public static let control = Modifiers(rawValue: 1 << 3)
    public static let function = Modifiers(rawValue: 1 << 4)

    /// Short form for logs and confirmation cards: "cmd+shift".
    public var label: String {
        var parts: [String] = []
        if contains(.control) { parts.append("ctrl") }
        if contains(.option) { parts.append("opt") }
        if contains(.shift) { parts.append("shift") }
        if contains(.command) { parts.append("cmd") }
        if contains(.function) { parts.append("fn") }
        return parts.joined(separator: "+")
    }
}

/// A key the agent can press. Characters are the unshifted key on a US layout; JevMac maps them
/// to virtual key codes.
public enum Key: Codable, Sendable, Hashable {
    case character(String)
    case named(NamedKey)

    public var label: String {
        switch self {
        case .character(let c): return c.lowercased()
        case .named(let n): return n.rawValue
        }
    }
}

public enum NamedKey: String, Codable, Sendable, CaseIterable {
    case `return`, enter, tab, space, escape
    /// Backspace: the key labelled "delete" on a Mac keyboard.
    case delete
    case forwardDelete
    case left, right, up, down, home, end, pageUp, pageDown
    case f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12
}

/// One key press with its own modifiers, for example cmd+delete.
public struct KeyCombo: Codable, Sendable, Hashable {
    public var key: Key
    public var modifiers: Modifiers
    public init(_ key: Key, _ modifiers: Modifiers = []) { self.key = key; self.modifiers = modifiers }
    public static func named(_ n: NamedKey, _ m: Modifiers = []) -> KeyCombo { KeyCombo(.named(n), m) }
    public static func char(_ c: String, _ m: Modifiers = []) -> KeyCombo { KeyCombo(.character(c), m) }

    public var label: String { modifiers.isEmpty ? key.label : "\(modifiers.label)+\(key.label)" }
}

public enum MouseButton: String, Codable, Sendable { case left, right }

/// The lowest level the agent speaks: one synthetic input event. An `EventSink` turns each into a
/// real event (JevMac, CGEvent, tagged as ours) or records it (tests). Nothing in JevCore posts.
public enum InputEvent: Codable, Sendable, Equatable {
    case mouseMove(to: ScreenPoint)
    case mouseDown(MouseButton, at: ScreenPoint)
    case mouseUp(MouseButton, at: ScreenPoint)
    /// A key press, down and up, with the modifiers in force carried as event flags. The agent
    /// never posts a bare modifier-down event, so a cancelled queue can never leave a key stuck.
    case keyDown(Key, modifiers: Modifiers)
    case keyUp(Key, modifiers: Modifiers)
    /// Unicode text typed as keystrokes, in one chunk.
    case text(String)
    /// Scroll by whole lines at a point. Positive `lines` scrolls the content down.
    case scroll(lines: Int, at: ScreenPoint)
}

/// Where synthetic events go. The live sink posts CGEvents tagged with our marker; tests use a
/// recording sink. A sink must never be handed an event the gate has not passed.
public protocol EventSink: Sendable {
    func post(_ event: InputEvent) async throws
}

/// A sink that keeps every event in order. For tests, and for dry runs.
public actor RecordingEventSink: EventSink {
    public private(set) var events: [InputEvent] = []
    /// Runs before each event is stored. Tests use it to inject a takeover mid-action.
    private var beforePost: (@Sendable (InputEvent) async -> Void)?
    public init() {}
    public func onBeforePost(_ hook: @escaping @Sendable (InputEvent) async -> Void) { beforePost = hook }
    public func post(_ event: InputEvent) async throws {
        if let beforePost { await beforePost(event) }
        events.append(event)
    }
}
