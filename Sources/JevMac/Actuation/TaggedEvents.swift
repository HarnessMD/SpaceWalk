import AppKit
import CoreGraphics
import Foundation
import JevCore
import Synchronization

/// Every synthetic event SpaceWalk makes carries this value in `eventSourceUserData`, so the
/// input monitor can tell our events from the user's (the opendive approach). An event without
/// it is the user, and cancels the queue.
public enum SpaceWalkEvent {
    /// "SPWK" in ASCII.
    public static let tag: Int64 = 0x5350_574B

    public static func tag(_ event: CGEvent) { event.setIntegerValueField(.eventSourceUserData, value: tag) }
    public static func isOurs(_ event: CGEvent) -> Bool { event.getIntegerValueField(.eventSourceUserData) == tag }
}

/// SpaceWalk acts for real only in two cases: in a virtual machine with SPACEWALK_LIVE_INPUT set to the
/// phrase below, or while the app's "Live actions" switch is on. The variable alone is not enough: a `.env` file
/// can set it. The switch starts off and is kept in memory. The double-clicked app turns it on by itself once the
/// person has finished onboarding, which says so; every other run leaves it to the person. `dryRunVariable` or
/// `--dry-run` keeps any run a dry run: development and test runs use it. Everything that acts asks here each time: the live sink, `MacExecutor`
/// (a dry run without it) and the suites.
public enum LiveInput {
    public static let variable = "SPACEWALK_LIVE_INPUT"
    public static let phrase = "vm-only"
    /// Whether macOS itself says it runs under a hypervisor. False when it does not answer.
    public static let isVirtualMachine: Bool = {
        var value: Int32 = 0, size = MemoryLayout<Int32>.size
        return sysctlbyname("kern.hv_vmm_present", &value, &size, nil, 0) == 0 && value == 1
    }()

    /// Set to anything but "0", this run stays a dry run and has no switch. It can only make a run safer, so a
    /// `.env` file may set it too.
    public static let dryRunVariable = "SPACEWALK_DRY_RUN"
    public static func staysDryRun(_ env: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        env[dryRunVariable].map { !$0.isEmpty && $0 != "0" } ?? false
    }

    private static let switchedOn = Mutex(false)
    public static var isSwitchedOn: Bool { switchedOn.withLock { $0 } }
    /// Only the app turns this on: for a person who has finished onboarding, or who confirmed the menu item.
    @MainActor public static func setSwitch(_ on: Bool) { switchedOn.withLock { $0 = on } }

    public static func isAllowed(_ env: [String: String] = ProcessInfo.processInfo.environment, inVM: Bool = isVirtualMachine,
                                 switchedOn: Bool = isSwitchedOn) -> Bool {
        switchedOn || (inVM && env[variable] == phrase)
    }

    /// For commands that make no sense as a dry run.
    public static func require() throws { if !isAllowed() { throw LiveInputError.disabled } }
}

public enum LiveInputError: Error, Equatable, CustomStringConvertible {
    case disabled
    case couldNotCreate(String)
    public var description: String {
        switch self {
        case .disabled: return "live input is off: it needs the Live actions switch in the app's menu, or a virtual machine and \(LiveInput.variable)=\(LiveInput.phrase)"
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
        case .press:
            // Not an event: the sink presses through accessibility (AXPress).
            throw LiveInputError.couldNotCreate("a background press")
        case .gesture, .clickInApp, .clickWithPointer:
            // More than one event: see `AppClick` and `PointerClick`.
            throw LiveInputError.couldNotCreate("a whole click")
        case .mouseMove(let p):
            made = CGEvent(mouseEventSource: CGEventSource(stateID: .privateState), mouseType: .mouseMoved, mouseCursorPosition: cg(p), mouseButton: .left)
            made?.flags = []
        case .mouseDown(let b, let p, _), .mouseUp(let b, let p):
            let down = { if case .mouseDown = event { return true }; return false }()
            let type: CGEventType = b == .left ? (down ? .leftMouseDown : .leftMouseUp) : (down ? .rightMouseDown : .rightMouseUp)
            made = CGEvent(mouseEventSource: CGEventSource(stateID: .privateState), mouseType: type, mouseCursorPosition: cg(p), mouseButton: b == .left ? .left : .right)
            made?.flags = []
            made?.setIntegerValueField(.mouseEventClickState, value: 1)
        case .keyDown(let k, let m), .keyUp(let k, let m):
            guard let code = keyCode(k) else { throw LiveInputError.couldNotCreate("key \(k.label)") }
            let down = { if case .keyDown = event { return true }; return false }()
            made = CGEvent(keyboardEventSource: CGEventSource(stateID: .privateState), virtualKey: code, keyDown: down)
            made?.flags = flags(m)
        case .text(let s):
            made = CGEvent(keyboardEventSource: CGEventSource(stateID: .privateState), virtualKey: 0, keyDown: true)
            let units = Array(s.utf16)
            units.withUnsafeBufferPointer { made?.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress) }
            made?.flags = []
        case .scroll(let lines, let p):
            // Positive lines scroll the content down, which is a negative wheel delta.
            made = CGEvent(scrollWheelEvent2Source: CGEventSource(stateID: .privateState), units: .line, wheelCount: 1, wheel1: Int32(-lines), wheel2: 0, wheel3: 0)
            made?.flags = []
            made?.location = cg(p)
        }
        guard let ev = made else { throw LiveInputError.couldNotCreate("\(event)") }
        SpaceWalkEvent.tag(ev)
        return ev
    }

    /// A text event needs a matching key up carrying the same string.
    public static func textUp(_ s: String) throws -> CGEvent {
        guard let up = CGEvent(keyboardEventSource: CGEventSource(stateID: .privateState), virtualKey: 0, keyDown: false) else { throw LiveInputError.couldNotCreate("text") }
        let units = Array(s.utf16)
        units.withUnsafeBufferPointer { up.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress) }
        up.flags = []
        SpaceWalkEvent.tag(up)
        return up
    }

    /// What the input monitor reports for an event it saw. The target app is the event's own
    /// target pid when the system set it; for keys and modifiers it falls back to the frontmost
    /// app, where they go. Unknown stays nil, which the runner treats as a takeover.
    public static func observation(_ event: CGEvent, type: CGEventType, frontmostPid: Int32? = nil) -> InputObservation {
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
        let raw = Int32(truncatingIfNeeded: event.getIntegerValueField(.eventTargetUnixProcessID))
        let keyish = kind == .keyDown || kind == .keyUp || kind == .flagsChanged
        let target: Int32? = raw > 0 ? raw : (keyish ? frontmostPid : nil)
        let mouse = kind == .mouseDown || kind == .mouseUp || kind == .mouseMove || kind == .scroll
        return InputObservation(kind, key: key, modifiers: modifiers(event.flags), isOurs: SpaceWalkEvent.isOurs(event),
                                targetPid: target, location: mouse ? ScreenPoint(x: event.location.x, y: event.location.y) : nil)
    }
}

/// The live sink: posts tagged CGEvents. A `press` (background click) is an accessibility
/// action only (AXPress): a posted click would go to whatever window is on top at the point.
/// Keys and text go to the app's process. Only the Drive-mode fallback (mouse move, down,
/// up) and scrolls use the HID event tap. Refuses everything unless `LiveInput.isAllowed()`.
public struct CGEventSink: EventSink {
    public typealias Poster = @Sendable (CGEvent, pid_t?) -> Void
    /// Presses an element by id through accessibility (AXPress); true when it did. The app
    /// wires this to the perception layer's element references (jev-cua's `ElementResolving`).
    public typealias Presser = @Sendable (String) async -> Bool
    /// What is under a screen point, compared with the element id the click is meant for.
    /// The app wires `AXHitTester`; the default knows nothing, so every positional click is refused.
    public typealias HitTester = @Sendable (ScreenPoint, String) async -> HitCheck
    private let targetPid: @Sendable () -> pid_t?
    private let poster: Poster
    private let presser: Presser
    private let hitTester: HitTester
    /// nil asks `LiveInput` before every event, so turning the switch off stops the next one.
    private let fixedAllowed: Bool?
    private var allowed: Bool { fixedAllowed ?? LiveInput.isAllowed() }

    public init(targetPid: @escaping @Sendable () -> pid_t? = { nil }, allowed: Bool? = nil,
                presser: @escaping Presser = { _ in false }, hitTester: @escaping HitTester = { _, _ in .unknown },
                poster: @escaping Poster = CGEventSink.systemPost) {
        self.targetPid = targetPid; self.fixedAllowed = allowed; self.presser = presser
        self.hitTester = hitTester; self.poster = poster
    }

    /// Kevin's #6 review, item 4: the gate judged the target's label, but a click lands on
    /// whatever is at the point (a row's centre on its Delete button, an overlay). Checked just
    /// before posting. AXPress needs no check: it acts on the element itself.
    public func check(_ point: ScreenPoint, isOn elementId: String) async throws {
        guard allowed else { throw LiveInputError.disabled }
        try await checkPoint(point, isOn: elementId)
    }

    func checkPoint(_ p: ScreenPoint, isOn id: String?) async throws {
        guard let id else { throw EventSinkError.wrongElement("I don't know what to click", detail: "a click with no target id") }
        switch await hitTester(p, id) {
        case .target:
            return
        case .inside(let label, let targetLabel):
            let judged = Set(LockedListGate.labelCategories(targetLabel).map(\.category))
            let found = LockedListGate.labelCategories(label).map(\.category)
            if let extra = found.first(where: { !judged.contains($0) }) {
                throw EventSinkError.wrongElement("the click would land on another button inside it that I haven't checked with you",
                                                  detail: "lands on \"\(label)\" inside \"\(targetLabel)\", a \(extra.rawValue) control")
            }
        case .covered:
            throw EventSinkError.covered
        case .elsewhere(let label):
            throw EventSinkError.wrongElement("the click would land on something else", detail: "lands on \"\(label)\"")
        case .unknown:
            throw EventSinkError.unreadable
        }
    }

    /// The live sink, wired to the perception layer's element references: AXPress first, and
    /// the hit test for every positional click. Use `LiveElements.sink()` in the app, which
    /// resolves ids in the snapshot the runner judged.
    public static func live(targetPid: @escaping @Sendable () -> pid_t?,
                            resolve: @escaping @Sendable (String) async -> AXUIElement?) -> CGEventSink {
        CGEventSink(targetPid: targetPid,
                    presser: { id in
                        // No answer in time can still be a press (a slow Send). False would click it again with the pointer.
                        func sent(_ result: AXError) -> Bool { result == .success || result == .cannotComplete }
                        guard let el = await resolve(id) else { return false }
                        if AX.string(el, kAXRoleAttribute) == kAXComboBoxRole,
                           AX.actions(el).contains(kAXShowMenuAction) {
                            return sent(AXUIElementPerformAction(el, kAXShowMenuAction as CFString))
                        }
                        // Text fields often support AXFocused but no press action. Confirm
                        // the caret moved before treating this as a successful click.
                        guard [kAXTextFieldRole, kAXTextAreaRole].contains(AX.string(el, kAXRoleAttribute) ?? ""),
                              !AX.actions(el).contains(kAXPressAction) else {
                            return sent(AXUIElementPerformAction(el, kAXPressAction as CFString))
                        }
                        guard let pid = targetPid(), let window = AX.element(el, kAXWindowAttribute),
                              InputFocus.isKey(window, pid: pid), LiveInput.isAllowed(),
                              AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success else { return false }
                        return await InputFocus.poll { _ in
                            AX.focusedElement(pid: pid) == el && InputFocus.isKey(window, pid: pid)
                        }
                    },
                    hitTester: AXHitTester.make(resolve: resolve))
    }

    public static let systemPost: Poster = { ev, pid in
        if let pid { ev.postToPid(pid) } else { ev.post(tap: .cghidEventTap) }
    }

    public func post(_ event: InputEvent) async throws {
        guard allowed else { throw LiveInputError.disabled }
        if case .press(let id, _) = event {
            // Background mode uses accessibility actions only (Kevin, #16/#22): a posted click
            // goes to whatever window is on top at that point, which may be another app's.
            if await presser(id) { return }
            throw EventSinkError.backgroundUnavailable("accessibility could not press the target")
        }
        if case .gesture(let gesture, let p, let id) = event {
            guard let pid = targetPid() else { throw EventSinkError.unreadable }
            if case .point = gesture {} else { try await checkPoint(p, isOn: id) }
            if case .drag(let end) = gesture { try await checkPoint(ScreenPoint(end.frame), isOn: end.id) }
            try await MainActor.run {
                let events = try AppClick.gesture(gesture, at: p, pid: pid)
                guard allowed, targetPid() == pid, !Task.isCancelled else { throw LiveInputError.disabled }
                for ev in events { poster(ev, pid) }
            }
            return
        }
        if case .clickInApp(let p) = event {
            guard let pid = targetPid() else { throw EventSinkError.unreadable }
            let click = try AppClick.events(at: p, pid: pid)
            poster(click.move, pid)
            try? await Task.sleep(for: .milliseconds(30))
            guard allowed else { throw LiveInputError.disabled }
            poster(click.down, pid)
            try? await Task.sleep(for: .milliseconds(30))   // a button looks for the release only after a moment
            poster(click.up, pid)   // always: a press is never left without its release
            return
        }
        if case .clickWithPointer(let p) = event {
            guard let pid = targetPid() else { throw EventSinkError.unreadable }
            return try await PointerClick.run(at: p, pid: pid, allowed: { allowed }) { poster($0, nil) }
        }
        let ev = try CGEventFactory.make(event)
        switch event {
        case .press, .gesture, .clickInApp, .clickWithPointer: return
        case .mouseDown(_, let p, let id):
            try await checkPoint(p, isOn: id)
            poster(ev, nil)
        case .mouseMove, .mouseUp, .scroll:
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

/// A click handed to one app with `CGEvent.postToPid`, a public call, so the user's pointer stays where it is.
/// The app can ignore it, and nothing says so: whoever sends it looks at the screen afterwards.
enum AppClick {
    /// Prepare the complete gesture before posting so a failed check never leaves a button down.
    @MainActor static func gesture(_ gesture: WindowGesture, at p: ScreenPoint, pid: pid_t) throws -> [CGEvent] {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let window = AX.focusedWindow(AX.app(pid)), let bounds = AX.frame(window),
              AX.focusedField(pid: pid)?.secure != true else { throw EventSinkError.covered }
        func inside(_ point: ScreenPoint) -> Bool {
            point.x >= bounds.x && point.y >= bounds.y && point.x < bounds.x + bounds.width && point.y < bounds.y + bounds.height
        }
        guard inside(p), let top = ScreenCapture.topWindow(at: p), top.pid == pid, top.frame == bounds else { throw EventSinkError.covered }
        var result: [CGEvent] = []
        func add(_ kind: NSEvent.EventType, _ point: ScreenPoint, count: Int = 1) throws {
            let pos = NSPoint(x: point.x - bounds.x, y: bounds.y + bounds.height - point.y)
            guard let event = NSEvent.mouseEvent(with: kind, location: pos, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: Int(top.id), context: nil, eventNumber: 0, clickCount: count, pressure: 1)?.cgEvent else { throw EventSinkError.unreadable }
            event.location = CGEventFactory.cg(point)
            event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(top.id))
            SpaceWalkEvent.tag(event)
            result.append(event)
        }
        switch gesture {
        case .point(let point, let frame):
            guard point == p, frame == bounds, LiveBrainSettings.vision else { throw EventSinkError.unreadable }
            let walk = AXWalker.walk(pid: pid, window: window)
            guard !walk.hasSecureField, !walk.truncated, !walk.cutShort else { throw EventSinkError.unreadable }
            try add(.leftMouseDown, p); try add(.leftMouseUp, p)
        case .rightClick:
            try add(.rightMouseDown, p); try add(.rightMouseUp, p)
        case .doubleClick:
            for n in 1...2 { try add(.leftMouseDown, p, count: n); try add(.leftMouseUp, p, count: n) }
        case .drag(let element):
            let end = ScreenPoint(element.frame)
            guard inside(end), ScreenCapture.topWindow(at: end)?.id == top.id else { throw EventSinkError.covered }
            try add(.leftMouseDown, p)
            for i in 1...12 {
                let t = Double(i) / 12
                try add(.leftMouseDragged, ScreenPoint(x: p.x + (end.x - p.x) * t, y: p.y + (end.y - p.y) * t))
            }
            try add(.leftMouseUp, end)
        }
        return result
    }

    /// Move, press and release. The window's number and the place inside it are in the events, since the system adds
    /// them only to events that come through the pointer.
    static func events(at p: ScreenPoint, pid: pid_t) throws -> (move: CGEvent, down: CGEvent, up: CGEvent) {
        guard let window = ScreenCapture.topWindow(at: p), let frame = window.frame else { throw EventSinkError.unreadable }
        guard window.pid == pid else { throw EventSinkError.covered }
        let inside = NSPoint(x: p.x - frame.x, y: frame.y + frame.height - p.y)   // from the window's bottom left
        func make(_ type: NSEvent.EventType) throws -> CGEvent {
            let made = NSEvent.mouseEvent(with: type, location: inside, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: Int(window.id),
                                          context: nil, eventNumber: 0, clickCount: type == .mouseMoved ? 0 : 1, pressure: type == .leftMouseDown ? 1 : 0)
            guard let ev = made?.cgEvent else { throw LiveInputError.couldNotCreate("a click in one app") }
            ev.location = CGEventFactory.cg(p)
            ev.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.id))
            ev.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window.id))
            ev.flags = []
            SpaceWalkEvent.tag(ev)
            return ev
        }
        return (try make(.mouseMoved), try make(.leftMouseDown), try make(.leftMouseUp))
    }

    /// Chromium takes clicks only as the pointer makes them, and Catalyst apps miss the ones sent to them, by the
    /// notes in Cua's driver (MIT). Told apart by what is in the app's bundle; nil when that can't be read.
    static func mayArrive(in app: AppIdentity) -> Bool? {
        let id = app.bundleId.lowercased()
        let chromium = LockedListGate.browserApps.filter { !$0.hasPrefix("com.apple.") && !["org.mozilla.firefox", "app.zen-browser.zen", "com.kagi.kagimacos", "com.duckduckgo.macos.browser"].contains($0) }
        if chromium.contains(where: { id == $0 || id.hasPrefix($0 + ".") }) { return false }
        guard let url = NSRunningApplication(processIdentifier: app.pid)?.bundleURL, let info = Bundle(url: url)?.infoDictionary else { return nil }
        let frameworks = url.appending(path: "Contents/Frameworks")
        return info["UIDeviceFamily"] == nil && !["Electron Framework", "Chromium Embedded Framework"].contains {
            FileManager.default.fileExists(atPath: frameworks.appending(path: $0 + ".framework").path)
        }
    }
}

/// Only the notch opts in. Other panels must keep their ordinary hit testing.
@MainActor public protocol PointerClickOverlay: AnyObject {
    func beginPointerClick()
    func endPointerClick()
}

/// One click with the user's own pointer, for a spot no other click reaches. The pointer is away for about a tenth of
/// a second. If the user's hand moves it meanwhile, it stays where they have it.
enum PointerClick {
    @MainActor
    static func run(at p: ScreenPoint, pid: pid_t, allowed: @Sendable () -> Bool, post: @Sendable (CGEvent) -> Void) async throws {
        try Task.checkCancellation()
        let overlays = NSApp?.windows.compactMap { $0 as? PointerClickOverlay } ?? []
        for overlay in overlays { overlay.beginPointerClick() }
        defer { for overlay in overlays { overlay.endPointerClick() } }

        func place() -> CGPoint? { CGEvent(source: nil)?.location }
        func isThere() -> Bool { place().map { abs($0.x - p.x) <= 2 && abs($0.y - p.y) <= 2 } ?? false }
        func window() throws -> UInt32 {
            guard let window = ScreenCapture.topWindow(at: p) else { throw EventSinkError.unreadable }
            guard window.pid == pid else { throw EventSinkError.covered }
            return window.id
        }
        func buttonHeld() -> Bool {
            [CGMouseButton.left, .right, .center].contains { CGEventSource.buttonState(.combinedSessionState, button: $0) }
        }
        // Counted too: a tap on the trackpad can be over before the button is looked at.
        func presses() -> [UInt32] {
            [CGEventType.leftMouseDown, .rightMouseDown, .otherMouseDown].map { CGEventSource.counterForEventType(.combinedSessionState, eventType: $0) }
        }
        let before = presses()
        // With a button held down, the move would drag something.
        guard let home = place(), !buttonHeld() else { throw EventSinkError.pointerMoved }
        let target = try window(), back = ScreenPoint(x: home.x, y: home.y)
        let made = try [InputEvent.mouseMove(to: p), .mouseDown(.left, at: p), .mouseUp(.left, at: p), .mouseMove(to: back)].map(CGEventFactory.make)
        for ev in made { ev.flags = [] }   // a plain click, whatever keys are down
        post(made[0])
        try? await Task.sleep(for: .milliseconds(40))
        guard isThere(), !buttonHeld(), presses() == before else { throw EventSinkError.pointerMoved }
        // Moving there can open something on top of the spot.
        guard !Task.isCancelled, allowed(), (try? window()) == target else {
            post(made[3])
            throw EventSinkError.covered
        }
        // Last look: a press of the user's own here would make two clicks.
        guard isThere(), !buttonHeld(), presses() == before else { throw EventSinkError.pointerMoved }
        post(made[1])
        try? await Task.sleep(for: .milliseconds(30))
        let untouched = isThere()
        // Always released, or the button would stay down. Off the spot, if that is where the hand has gone.
        if !untouched, let hand = place() { made[2].location = hand }
        post(made[2])
        guard untouched else { return }
        try? await Task.sleep(for: .milliseconds(30))
        if isThere(), !buttonHeld() { post(made[3]) }
    }
}

/// What `CGEventSink` finds under a click point.
public enum HitCheck: Sendable, Equatable {
    /// The target element itself.
    case target
    /// A descendant of the target, with its own label and the target's.
    case inside(label: String, targetLabel: String)
    /// Some other element.
    case elsewhere(label: String)
    /// An element of another app: its window is over the target's.
    case covered
    /// Nothing could be read, or the target id is not resolvable.
    case unknown
}

/// The live hit test: `AXUIElementCopyElementAtPosition`, then up the parents to the target.
/// `resolve` maps an element id to the perception layer's element reference.
public enum AXHitTester {
    public static func make(resolve: @escaping @Sendable (String) async -> AXUIElement?) -> CGEventSink.HitTester {
        { point, id in
            guard let target = await resolve(id) else { return .unknown }
            var found: AXUIElement?
            let system = AXUIElementCreateSystemWide()
            guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &found) == .success,
                  let hit = found else { return .unknown }
            // Another app's window over the point: the target app is behind it.
            var hitPid: pid_t = 0, targetPid: pid_t = 0
            if AXUIElementGetPid(hit, &hitPid) == .success, AXUIElementGetPid(target, &targetPid) == .success,
               hitPid != targetPid { return .covered }
            let label = Self.label(hit)
            var node: AXUIElement? = hit
            for depth in 0..<32 {
                guard let n = node else { break }
                if CFEqual(n, target) { return depth == 0 ? .target : .inside(label: label, targetLabel: Self.label(target)) }
                node = Self.parent(n)
            }
            return .elsewhere(label: label)
        }
    }

    static func label(_ el: AXUIElement) -> String {
        [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].lazy
            .compactMap { AX.string(el, $0) }.first { !$0.isEmpty } ?? ""
    }

    static func parent(_ el: AXUIElement) -> AXUIElement? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXParentAttribute as CFString, &v) == .success, let v,
              CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }
}
