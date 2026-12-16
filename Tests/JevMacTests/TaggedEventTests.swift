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
        let o = CGEventFactory.observation(ev, type: .keyDown)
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
        #expect(!LiveInput.isAllowed([:]))
        #expect(!LiveInput.isAllowed([LiveInput.variable: "1"]))
        #expect(LiveInput.isAllowed([LiveInput.variable: LiveInput.phrase]))
        let log = PostLog()
        let sink = CGEventSink(allowed: false, poster: { log.add($0, $1) })
        await #expect(throws: LiveInputError.disabled) { try await sink.post(.keyDown(.named(.tab), modifiers: [])) }
        #expect(log.all.isEmpty)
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
    }

    // MARK: background clicks (Pam, SWL-21): the user's pointer is never touched

    @Test func aBackgroundPressUsesAccessibilityFirst() async throws {
        let log = PostLog()
        let sink = CGEventSink(targetPid: { 9 }, allowed: true, presser: { _ in true }, poster: { log.add($0, $1) })
        try await sink.post(.press(elementId: "e02", at: Self.p))
        #expect(log.all.isEmpty, "AXPress worked, so nothing was posted")
    }

    @Test func elseItPostsATaggedClickToTheAppNotThePointer() async throws {
        let log = PostLog()
        let sink = CGEventSink(targetPid: { 9 }, allowed: true, presser: { _ in false }, poster: { log.add($0, $1) })
        try await sink.post(.press(elementId: "e02", at: Self.p))
        #expect(log.all.count == 2)
        #expect(log.all.allSatisfy { $0.1 == 9 && SpaceWalkEvent.isOurs($0.0) && $0.0.location == CGPoint(x: 140, y: 110) })
        #expect(log.all.map { $0.0.type } == [.leftMouseDown, .leftMouseUp])
    }

    @Test func withNeitherTheRunnerHearsItNeedsThePointer() async {
        let sink = CGEventSink(targetPid: { nil }, allowed: true, presser: { _ in false }, poster: { _, _ in })
        await #expect(throws: EventSinkError.backgroundUnavailable("no app process for e02")) {
            try await sink.post(.press(elementId: "e02", at: Self.p))
        }
    }
}
