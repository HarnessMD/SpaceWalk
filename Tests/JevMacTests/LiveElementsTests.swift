import ApplicationServices
import Testing
import JevCore
@testable import JevMac

/// The live sink resolves ids only in the snapshot the runner last observed. Nothing here posts
/// input: the sink refuses without SPACEWALK_LIVE_INPUT, and the references are never acted on.
struct LiveElementsTests {
    actor Screens: Perceiving, ElementResolving {
        var next: [Observation]
        var current: Observation
        private(set) var asked: [String] = []
        let ref = AXUIElementCreateApplication(1)   // a reference only: never acted on
        init(_ screens: [Observation]) { next = screens; current = screens[0] }
        func observe() async -> Observation {
            current = next.count > 1 ? next.removeFirst() : next[0]
            return current
        }
        func invalidate() async {}
        func resolve(elementId: String, snapshotId: String) async -> ElementRef? {
            asked.append(snapshotId)
            let o = current
            guard o.snapshotId == snapshotId, let e = o.elements.first(where: { $0.id == elementId }) else { return nil }
            return ElementRef(element: e, ref: ref, pid: o.app.pid)
        }
    }

    static func screen(_ id: String, pid: Int32, elements: [String]) -> Observation {
        Observation(snapshotId: id, takenAt: 0, app: AppIdentity(name: "Notes", bundleId: "com.apple.Notes", pid: pid), focusedField: nil,
                    elements: elements.map { Element(id: $0, role: "button", text: "OK", where: "center", editable: false, secure: false,
                                                     frame: Frame(x: 0, y: 0, width: 10, height: 10)) },
                    truncated: false, tookMs: 0)
    }

    @Test func nothingResolvesBeforeTheRunnerHasLooked() async {
        let live = LiveElements(Screens([Self.screen("s1", pid: 7, elements: ["e1"])]))
        #expect(await live.element("e1") == nil)
        #expect(live.targetPid == nil)
    }

    @Test func idsResolveInTheLastObservedSnapshotOnly() async {
        let screens = Screens([Self.screen("s1", pid: 7, elements: ["e1"]), Self.screen("s2", pid: 7, elements: ["e2"])])
        let live = LiveElements(screens)
        _ = await live.observe()
        #expect(await live.element("e1") != nil)
        #expect(live.targetPid == 7)
        _ = await live.observe()
        #expect(await live.element("e1") == nil, "e1 belonged to s1; the runner now judges s2")
        #expect(await live.element("e2") != nil)
        #expect(await screens.asked == ["s1", "s2", "s2"])
    }

    @Test func theLiveSinkStillRefusesWithoutTheVMPhrase() async {
        let live = LiveElements(Screens([Self.screen("s1", pid: 7, elements: ["e1"])]))
        _ = await live.observe()
        let sink = live.sink()
        await #expect(throws: LiveInputError.disabled) { try await sink.post(.press(elementId: "e1", at: ScreenPoint(x: 5, y: 5))) }
        await #expect(throws: LiveInputError.disabled) { try await sink.check(ScreenPoint(x: 5, y: 5), isOn: "e1") }
    }
}
