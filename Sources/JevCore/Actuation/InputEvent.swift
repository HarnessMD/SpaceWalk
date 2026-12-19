import Foundation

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
    /// A click that never touches the user's pointer: the sink presses the element through
    /// accessibility (AXPress). It throws `EventSinkError.backgroundUnavailable` when it can't.
    case press(elementId: String, at: ScreenPoint)
    /// A click sent to the target app alone, at a point of its front window. It never touches the user's pointer
    /// either, but nothing says whether it arrived. It throws `EventSinkError.covered` when another window is on top.
    case gesture(WindowGesture, at: ScreenPoint, on: String?)
    case clickInApp(at: ScreenPoint)
    /// One click with the user's own pointer, which is put back afterwards. It throws `EventSinkError.covered` when
    /// another window is on top, and `.pointerMoved`, with nothing clicked, when the user's hand was on the mouse.
    case clickWithPointer(at: ScreenPoint)
    case mouseMove(to: ScreenPoint)
    /// `on` names the element the click is meant for, so the live sink can check what is
    /// under the point just before it posts.
    case mouseDown(MouseButton, at: ScreenPoint, on: String? = nil)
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
    /// Checks, before anything is posted, that a click at `point` would land on `elementId`.
    /// Throws `EventSinkError.wrongElement` if not. The live sink hit-tests; others accept.
    func check(_ point: ScreenPoint, isOn elementId: String) async throws
    /// False for a dry run: nothing is sent, so there is no result to look for.
    var acts: Bool { get }
}

extension EventSink {
    public func check(_ point: ScreenPoint, isOn elementId: String) async throws {}
    public var acts: Bool { true }
}

public enum EventSinkError: Error, Equatable {
    /// A background click (`press`) is not possible here; only the real pointer could do it.
    case backgroundUnavailable(String)
    /// The element under the click point is not the judged target (or holds a locked control
    /// the target did not). Never retried with the pointer: it would land on the same thing.
    /// `reason` reaches the panel: a clause with no "point", "target" or screen text (Pam).
    /// `detail` (the label found, the category) goes to the notes only.
    case wrongElement(String, detail: String = "")
    /// Another app's window is over the click point: the target app is behind it.
    case covered
    /// The hit test could not read what is under the point.
    case unreadable
    /// The user moved or held the mouse while SpaceWalk was borrowing it. Nothing was clicked.
    case pointerMoved
}

/// A sink that keeps every event in order. For tests, and for dry runs.
public actor RecordingEventSink: EventSink {
    public private(set) var events: [InputEvent] = []
    /// Whether `press` works. Tests turn it off to reach the real-pointer fallback.
    public private(set) var backgroundPress = true
    public func setBackgroundPress(_ on: Bool) { backgroundPress = on }
    /// What `check` throws. Tests set it to stand in for the live hit test.
    private var checkError: EventSinkError?
    public func setCheckError(_ e: EventSinkError?) { checkError = e }
    public func check(_ point: ScreenPoint, isOn elementId: String) async throws {
        if let checkError { throw checkError }
    }
    /// Runs before each event is stored. Tests use it to inject a takeover mid-action.
    private var beforePost: (@Sendable (InputEvent) async -> Void)?
    public init() {}
    public func onBeforePost(_ hook: @escaping @Sendable (InputEvent) async -> Void) { beforePost = hook }
    public func post(_ event: InputEvent) async throws {
        if let beforePost { await beforePost(event) }
        if case .press(let id, _) = event, !backgroundPress { throw EventSinkError.backgroundUnavailable("no background press for \(id)") }
        events.append(event)
    }
}
