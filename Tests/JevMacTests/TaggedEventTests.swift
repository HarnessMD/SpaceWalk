import CoreGraphics
import Foundation
import JevCore
import Testing
@testable import JevMac

/// These tests build CGEvents and never post one. Posting goes through an injected poster that
/// only records, and the live sink is checked to refuse by default.
final class PostLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [(CGEvent, pid_t?)] = []
    func add(_ e: CGEvent, _ pid: pid_t?) { lock.withLock { items.append((e, pid)) } }
    var all: [(CGEvent, pid_t?)] { lock.withLock { items } }
}

/// The element-list seam, faked with one fixed screen.
struct StillScreen: Perceiving {
    let o: Observation
    init(_ o: Observation) { self.o = o }
    func observe() async -> Observation { o }
    func invalidate() async {}
}

struct TaggedEventTests {
    static let p = ScreenPoint(x: 140, y: 110)
    static let every: [InputEvent] = [
        .mouseMove(to: p), .mouseDown(.left, at: p), .mouseUp(.left, at: p), .mouseDown(.right, at: p),
        .keyDown(.named(.delete), modifiers: .command), .keyUp(.character("a"), modifiers: []),
        .text("milk"), .scroll(lines: 3, at: p),
    ]

    @Test func everyEventWeMakeIsTagged() throws {
        for e in Self.every {
            let ev = try CGEventFactory.make(e)
            #expect(SpaceWalkEvent.isOurs(ev), "\(e)")
        }
        #expect(SpaceWalkEvent.isOurs(try CGEventFactory.textUp("milk")))
    }

    @Test func anUntaggedEventIsTheUser() throws {
        let user = try #require(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: .zero, mouseButton: .left))
        let o = CGEventFactory.observation(user, type: .mouseMoved)
        #expect(!o.isOurs && o.isUserTakeover)
        let ours = try CGEventFactory.make(.mouseMove(to: Self.p))
        #expect(!CGEventFactory.observation(ours, type: .mouseMoved).isUserTakeover)
    }

    @Test func keysCarryTheirModifiersAsFlags() throws {
        let ev = try CGEventFactory.make(.keyDown(.named(.delete), modifiers: [.command, .shift]))
        #expect(ev.getIntegerValueField(.keyboardEventKeycode) == 51)
        #expect(ev.flags.contains(.maskCommand) && ev.flags.contains(.maskShift) && !ev.flags.contains(.maskAlternate))
        let o = CGEventFactory.observation(ev, type: .keyDown, frontmostPid: 77)
        #expect(o.targetPid == 77, "a key goes to the frontmost app")
        #expect(o.key == .named(.delete) && o.modifiers == [.command, .shift] && o.isOurs)
    }

    @Test func keyCodesRoundTrip() {
        for n in NamedKey.allCases {
            let code = CGEventFactory.keyCode(.named(n))
            #expect(code != nil, "\(n)")
            if let code { #expect(CGEventFactory.key(for: code) == .named(n)) }
        }
        #expect(CGEventFactory.keyCode(.character("Q")) == 12)
        #expect(CGEventFactory.keyCode(.character("ab")) == nil)
    }

    @Test func clicksAndScrollsLandOnThePoint() throws {
        let down = try CGEventFactory.make(.mouseDown(.left, at: Self.p))
        #expect(down.location == CGPoint(x: 140, y: 110))
        #expect(down.getIntegerValueField(.mouseEventClickState) == 1)
        let scroll = try CGEventFactory.make(.scroll(lines: 3, at: Self.p))
        #expect(scroll.getIntegerValueField(.scrollWheelEventDeltaAxis1) == -3)
    }

    @Test func theLiveSinkIsOffByDefault() async {
        #expect(!LiveInput.isAllowed([:], inVM: true))
        #expect(!LiveInput.isAllowed([LiveInput.variable: "1"], inVM: true))
        #expect(LiveInput.isAllowed([LiveInput.variable: LiveInput.phrase], inVM: true))
        #expect(!LiveInput.isAllowed([LiveInput.variable: LiveInput.phrase], inVM: false), "never on a person's own Mac, whatever .env says")
        #expect(!LiveInput.isSwitchedOn, "the menu switch is off at launch")
        #expect(LiveInput.isAllowed([:], inVM: false, switchedOn: true), "only the menu switch allows it there")
        let log = PostLog()
        let sink = CGEventSink(allowed: false, poster: { log.add($0, $1) })
        await #expect(throws: LiveInputError.disabled) { try await sink.post(.keyDown(.named(.tab), modifiers: [])) }
        #expect(log.all.isEmpty)
    }

    @Test func theExecutorIsADryRunUnlessLiveInputIsAllowed() async {
        let executor = MacExecutor(mode: .live, liveAllowed: false)
        #expect(executor.mode == .dryRun)
        let step = Candidate(id: "c1", snapshotId: "s", action: .pressEscape, expectedPostcondition: "")
        let seen = Observation(snapshotId: "s", takenAt: 0, app: AppIdentity(name: "Notes", bundleId: "com.apple.Notes", pid: 1), focusedField: nil, elements: [], truncated: false, tookMs: 0)
        #expect(await executor.execute(step, observation: seen).result.detail == "dry run: not executed")
        #expect(MacExecutor(mode: .live, liveAllowed: true).mode == .live)
        #expect(MacExecutor(mode: .dryRun, liveAllowed: true).mode == .dryRun)
    }

    @Test func theSinkRoutesKeysToTheAppAndMouseToTheSystem() async throws {
        let log = PostLog()
        let sink = CGEventSink(targetPid: { 4242 }, allowed: true, poster: { log.add($0, $1) })
        try await sink.post(.keyDown(.named(.tab), modifiers: []))
        try await sink.post(.text("hi"))
        try await sink.post(.mouseMove(to: Self.p))
        #expect(log.all.map(\.1) == [4242, 4242, 4242, nil], "text posts a down and an up")
        #expect(log.all.allSatisfy { SpaceWalkEvent.isOurs($0.0) })
    }

    @Test func theRunnerDrivesTheTaggedSinkEndToEnd() async throws {
        let log = PostLog()
        let sink = CGEventSink(targetPid: { 7 }, allowed: true, poster: { log.add($0, $1) })
        let field = Element(id: "e01", role: "textarea", text: "Body", where: "center", editable: true, secure: false,
                            frame: Frame(x: 0, y: 0, width: 100, height: 20))
        let screen = Observation(snapshotId: "s1", takenAt: 0, app: AppIdentity(name: "Notes", bundleId: "com.apple.Notes", pid: 7),
                                 focusedField: FocusedField(role: "textarea"), elements: [field], truncated: false, tookMs: 0)
        let runner = ActionRunner(sink: sink, perception: StillScreen(screen))
        await runner.enqueue([.init(.type(text: "milk", elementId: nil)), .init(.key(.named(.delete, .command)))])
        let results = await runner.run()
        #expect(results.map(\.1) == [.done, .declined(.no)], "cmd+delete waits for a Yes the default never gives")
        #expect(log.all.count == 2)
        // Feeding our own posted events back as the monitor would is not a takeover.
        for (ev, _) in log.all { await runner.observe(CGEventFactory.observation(ev, type: .keyDown)) }
        #expect(await runner.state == .ready)
    }

    @Test func theAgentCursorIsDrawnInEachDisplaysOwnCoordinates() {
        // A second display to the right of a 1440 pt main display.
        #expect(AgentCursorOverlay.local(ScreenPoint(x: 1500, y: 50), displayOrigin: ScreenPoint(x: 1440, y: 0)) == CGPoint(x: 60, y: 50))
        #expect(AgentCursorOverlay.local(ScreenPoint(x: 100, y: 50), displayOrigin: ScreenPoint(x: 0, y: 0)) == CGPoint(x: 100, y: 50))
        // Pam: a flight starts at the drawn tip, else beside the user's pointer.
        #expect(AgentCursorOverlay.flightStart(tip: ScreenPoint(x: 5, y: 5), pointer: ScreenPoint(x: 400, y: 300)) == ScreenPoint(x: 5, y: 5))
        #expect(AgentCursorOverlay.flightStart(tip: nil, pointer: ScreenPoint(x: 400, y: 300)) == ScreenPoint(x: 435, y: 325))
        let f = AgentCursorOverlay.Flight(from: ScreenPoint(x: 0, y: 0), target: ScreenPoint(x: 100, y: 50),
                                          started: Date(timeIntervalSince1970: 0), travelMs: 1000)
        #expect(f.position(at: Date(timeIntervalSince1970: 0.5)) == ScreenPoint(x: 50, y: 25), "a pause mid-flight freezes here")
        #expect(f.position(at: Date(timeIntervalSince1970: 9)) == ScreenPoint(x: 100, y: 50))
        #expect(AgentCursorOverlay.levelRawValue > Int(CGWindowLevelForKey(.popUpMenuWindow)), "above open menus")
        #expect(AgentCursorOverlay.aboveLevelRawValue > AgentCursorOverlay.levelRawValue)
        // Darrell: Clear follows the display that reported it; a late nil from another is ignored.
        var c = ClearTracker()
        let x = CGRect(x: 10, y: 10, width: 16, height: 16)
        #expect(c.report(x, display: 1, phase: .paused) == .show(x))
        #expect(c.report(x, display: 2, phase: .paused) == .show(x), "the tip crossed to display 2")
        #expect(c.report(nil, display: 1, phase: .paused) == .ignore, "late nil from display 1")
        #expect(c.owner == 2)
        #expect(c.report(nil, display: 2, phase: .paused) == .hide)
        #expect(c.report(x, display: 1, phase: .showing) == .show(x))
        #expect(c.report(x, display: 1, phase: .acting) == .hide)
        // Darrell's measured Clear x: 24 pt square centred on it, in AppKit's bottom-left space.
        let r = AgentCursorOverlay.clearPanelFrame(CGRect(x: 100, y: 40, width: 16, height: 16),
                                                   displayOrigin: ScreenPoint(x: 1440, y: 0), primaryHeight: 900)
        #expect(r == CGRect(x: 1440 + 108 - 12, y: 900 - 48 - 12, width: 24, height: 24))
    }

    // MARK: background clicks (Pam, SWL-21): the user's pointer is never touched

    @Test func aBackgroundPressUsesAccessibilityFirst() async throws {
        let log = PostLog()
        let sink = CGEventSink(targetPid: { 9 }, allowed: true, presser: { _ in true }, poster: { log.add($0, $1) })
        try await sink.post(.press(elementId: "e02", at: Self.p))
        #expect(log.all.isEmpty, "AXPress worked, so nothing was posted")
    }

    @Test func withoutAccessibilityABackgroundClickIsNeverPosted() async {
        // Kevin: background mode uses accessibility actions only. A click posted to the app
        // would land on whatever window is on top at that point.
        let log = PostLog()
        let sink = CGEventSink(targetPid: { 9 }, allowed: true, presser: { _ in false }, hitTester: { _, _ in .target },
                               poster: { log.add($0, $1) })
        await #expect(throws: EventSinkError.backgroundUnavailable("accessibility could not press the target")) {
            try await sink.post(.press(elementId: "e02", at: Self.p))
        }
        #expect(log.all.isEmpty)
    }

    // MARK: Kevin's #6 review, item 4: what is under the point is checked before posting

    static func sink(_ check: HitCheck, _ log: PostLog) -> CGEventSink {
        CGEventSink(targetPid: { 9 }, allowed: true, presser: { _ in false }, hitTester: { _, _ in check }, poster: { log.add($0, $1) })
    }

    @Test func aClickThatWouldLandOnSomethingElseIsNeverPosted() async {
        let log = PostLog()
        await #expect(throws: EventSinkError.wrongElement("the click would land on something else", detail: "lands on \"Delete\"")) {
            try await Self.sink(.elsewhere(label: "Delete"), log).post(.mouseDown(.left, at: Self.p, on: "e02"))
        }
        await #expect(throws: EventSinkError.self) {
            try await Self.sink(.elsewhere(label: "Overlay"), log).post(.mouseDown(.left, at: Self.p, on: "e02"))
        }
        await #expect(throws: EventSinkError.self) {
            try await Self.sink(.unknown, log).check(Self.p, isOn: "e02")
        }
        await #expect(throws: EventSinkError.self) {
            try await Self.sink(.target, log).post(.mouseDown(.left, at: Self.p))
        }
        #expect(log.all.isEmpty)
    }

    @Test func anotherAppsWindowOverThePointIsCovered() async {
        let log = PostLog()
        await #expect(throws: EventSinkError.covered) {
            try await Self.sink(.covered, log).post(.mouseDown(.left, at: Self.p, on: "e02"))
        }
        #expect(log.all.isEmpty)
    }

    @Test func aLockedControlInsideTheTargetIsRefused() async throws {
        let log = PostLog()
        // A mail row's centre falls on its Delete button: the row was judged, the button was not.
        await #expect(throws: EventSinkError.self) {
            try await Self.sink(.inside(label: "Delete", targetLabel: "Lunch on Friday"), log).post(.mouseDown(.left, at: Self.p, on: "e04"))
        }
        #expect(log.all.isEmpty)
        // The Send button's own text label is the same control the person approved.
        try await Self.sink(.inside(label: "Send", targetLabel: "Send"), log).post(.mouseDown(.left, at: Self.p, on: "e05"))
        try await Self.sink(.inside(label: "Lunch on Friday", targetLabel: "Inbox row"), log).post(.mouseDown(.left, at: Self.p, on: "e04"))
        #expect(log.all.count == 2)
    }

    @Test func pressThroughAccessibilityNeedsNoHitTest() async throws {
        let log = PostLog()
        let sink = CGEventSink(targetPid: { 9 }, allowed: true, presser: { _ in true }, hitTester: { _, _ in .elsewhere(label: "x") },
                               poster: { log.add($0, $1) })
        try await sink.post(.press(elementId: "e02", at: Self.p))
        #expect(log.all.isEmpty)
    }

    @Test func aTargetCoveredByAnotherAppsWindowIsRefusedAndNothingIsPosted() async {
        let log = PostLog()
        let sink = Self.sink(.covered, log)
        let row = Element(id: "e04", role: "row", text: "Lunch on Friday", where: "center", editable: false, secure: false,
                          frame: Frame(x: 0, y: 0, width: 300, height: 20))
        let screen = Observation(snapshotId: "s1", takenAt: 0, app: AppIdentity(name: "Mail", bundleId: "com.apple.mail", pid: 9),
                                 focusedField: nil, elements: [row], truncated: false, tookMs: 0)
        let runner = ActionRunner(sink: sink, perception: StillScreen(screen), allowPointer: true, sleep: { _ in })
        await runner.enqueue([.init(.click(elementId: "e04"))])
        let results = await runner.run()
        // AXPress fails and Drive borrows the pointer, but another window now covers the row.
        #expect(results.map(\.1) == [.refused("I can't click Lunch on Friday while Mail is behind another window. Bring Mail to the front, then ask again.")])
        #expect(log.all.isEmpty, "not even the pointer move")
    }
}
