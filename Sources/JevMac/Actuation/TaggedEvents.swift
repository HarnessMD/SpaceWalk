import AppKit
import CoreGraphics
import Foundation
import JevCore

/// Every synthetic event SpaceWalk makes carries this value in `eventSourceUserData`, so the
/// input monitor can tell our events from the user's (the opendive approach). An event without
/// it is the user, and cancels the queue.
public enum SpaceWalkEvent {
    /// "SPWK" in ASCII.
    public static let tag: Int64 = 0x5350_574B

    public static func tag(_ event: CGEvent) { event.setIntegerValueField(.eventSourceUserData, value: tag) }
    public static func isOurs(_ event: CGEvent) -> Bool { event.getIntegerValueField(.eventSourceUserData) == tag }
}

/// Live input is off unless the process is started with SPACEWALK_LIVE_INPUT set to the phrase
/// below. Our rule bars live actuation before phase 6 outside a VM; this makes the rule code.
public enum LiveInput {
    public static let variable = "SPACEWALK_LIVE_INPUT"
    public static let phrase = "vm-only"
    public static func isAllowed(_ env: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        env[variable] == phrase
    }
}

public enum LiveInputError: Error, Equatable, CustomStringConvertible {
    case disabled
    case couldNotCreate(String)
    public var description: String {
        switch self {
        case .disabled: return "live input is off (set \(LiveInput.variable)=\(LiveInput.phrase), in a VM only)"
        case .couldNotCreate(let what): return "could not create the event for \(what)"
        }
    }
}

/// Builds tagged CGEvents from `InputEvent`s. It never posts: building is safe anywhere, tests included.
public enum CGEventFactory {
    public static func keyCode(_ key: Key) -> CGKeyCode? {
        switch key {
        case .character(let s):
            guard s.count == 1, let ch = s.lowercased().first else { return nil }
            return Keys.keyCode(for: ch)
        case .named(let n): return namedCodes[n]
        }
    }

    static let namedCodes: [NamedKey: CGKeyCode] = [
        .return: 36, .enter: 76, .tab: 48, .space: 49, .escape: 53, .delete: 51, .forwardDelete: 117,
        .left: 123, .right: 124, .down: 125, .up: 126, .home: 115, .end: 119, .pageUp: 116, .pageDown: 121,
        .f1: 122, .f2: 120, .f3: 99, .f4: 118, .f5: 96, .f6: 97, .f7: 98, .f8: 100, .f9: 101, .f10: 109, .f11: 103, .f12: 111,
    ]

    public static func key(for code: CGKeyCode) -> Key? {
        if let n = namedCodes.first(where: { $0.value == code })?.key { return .named(n) }
        for ch in "abcdefghijklmnopqrstuvwxyz0123456789=-][';\\,/.`" where Keys.keyCode(for: ch) == code { return .character(String(ch)) }
        return nil
    }

    public static func flags(_ m: Modifiers) -> CGEventFlags {
        var f: CGEventFlags = []
        if m.contains(.command) { f.insert(.maskCommand) }
        if m.contains(.shift) { f.insert(.maskShift) }
        if m.contains(.option) { f.insert(.maskAlternate) }
        if m.contains(.control) { f.insert(.maskControl) }
        if m.contains(.function) { f.insert(.maskSecondaryFn) }
        return f
    }

    public static func modifiers(_ f: CGEventFlags) -> Modifiers {
        var m: Modifiers = []
        if f.contains(.maskCommand) { m.insert(.command) }
        if f.contains(.maskShift) { m.insert(.shift) }
        if f.contains(.maskAlternate) { m.insert(.option) }
        if f.contains(.maskControl) { m.insert(.control) }
        if f.contains(.maskSecondaryFn) { m.insert(.function) }
        return m
    }

    static func cg(_ p: ScreenPoint) -> CGPoint { CGPoint(x: p.x, y: p.y) }

    /// The tagged CGEvent for one input event.
    public static func make(_ event: InputEvent) throws -> CGEvent {
        let made: CGEvent?
        switch event {
        case .mouseMove(let p):
            made = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: cg(p), mouseButton: .left)
        case .mouseDown(let b, let p), .mouseUp(let b, let p):
            let down = { if case .mouseDown = event { return true }; return false }()
            let type: CGEventType = b == .left ? (down ? .leftMouseDown : .leftMouseUp) : (down ? .rightMouseDown : .rightMouseUp)
            made = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: cg(p), mouseButton: b == .left ? .left : .right)
            made?.setIntegerValueField(.mouseEventClickState, value: 1)
        case .keyDown(let k, let m), .keyUp(let k, let m):
            guard let code = keyCode(k) else { throw LiveInputError.couldNotCreate("key \(k.label)") }
            let down = { if case .keyDown = event { return true }; return false }()
            made = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
            made?.flags = flags(m)
        case .text(let s):
            made = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)
            let units = Array(s.utf16)
            units.withUnsafeBufferPointer { made?.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress) }
            made?.flags = []
        case .scroll(let lines, let p):
            // Positive lines scroll the content down, which is a negative wheel delta.
            made = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: Int32(-lines), wheel2: 0, wheel3: 0)
            made?.location = cg(p)
        }
        guard let ev = made else { throw LiveInputError.couldNotCreate("\(event)") }
        SpaceWalkEvent.tag(ev)
        return ev
    }

    /// A text event needs a matching key up carrying the same string.
    public static func textUp(_ s: String) throws -> CGEvent {
        guard let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else { throw LiveInputError.couldNotCreate("text") }
        let units = Array(s.utf16)
        units.withUnsafeBufferPointer { up.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress) }
        up.flags = []
        SpaceWalkEvent.tag(up)
        return up
    }

    /// What the input monitor reports for an event it saw.
    public static func observation(_ event: CGEvent, type: CGEventType) -> InputObservation {
        let kind: InputObservation.Kind
        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: kind = .mouseMove
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: kind = .mouseDown
        case .leftMouseUp, .rightMouseUp, .otherMouseUp: kind = .mouseUp
        case .keyDown: kind = .keyDown
        case .keyUp: kind = .keyUp
        case .flagsChanged: kind = .flagsChanged
        case .scrollWheel: kind = .scroll
        default: kind = .other
        }
        let key = (kind == .keyDown || kind == .keyUp) ? self.key(for: CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))) : nil
        return InputObservation(kind, key: key, modifiers: modifiers(event.flags), isOurs: SpaceWalkEvent.isOurs(event))
    }
}

/// The live sink: posts tagged CGEvents. Mouse and scroll go through the HID event tap; keys and
/// text go to the front app's process when one is given, so they never move the pointer.
/// Refuses everything unless `LiveInput.isAllowed()`.
public struct CGEventSink: EventSink {
    public typealias Poster = @Sendable (CGEvent, pid_t?) -> Void
    private let targetPid: @Sendable () -> pid_t?
    private let poster: Poster
    private let allowed: Bool

    public init(targetPid: @escaping @Sendable () -> pid_t? = { nil }, allowed: Bool = LiveInput.isAllowed(),
                poster: @escaping Poster = CGEventSink.systemPost) {
        self.targetPid = targetPid; self.allowed = allowed; self.poster = poster
    }

    public static let systemPost: Poster = { ev, pid in
        if let pid { ev.postToPid(pid) } else { ev.post(tap: .cghidEventTap) }
    }

    public func post(_ event: InputEvent) async throws {
        guard allowed else { throw LiveInputError.disabled }
        let ev = try CGEventFactory.make(event)
        switch event {
        case .mouseMove, .mouseDown, .mouseUp, .scroll:
            poster(ev, nil)
        case .keyDown, .keyUp:
            poster(ev, targetPid())
        case .text(let s):
            let pid = targetPid()
            poster(ev, pid)
            poster(try CGEventFactory.textUp(s), pid)
        }
        // Give the target app a moment, as jev-cua's Keys does between events.
        try? await Task.sleep(for: .milliseconds(15))
    }
}
