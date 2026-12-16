import Testing
@testable import JevMac

struct AgentPanelTests {
    @Test func coveredWindowUsesItsOwnAppAndHidesTheOutline() {
        let covered = PanelWindowVisibility.covered(app: "Notes")
        #expect(covered.label(for: .window) == "Notes")
        #expect(!covered.allowsOutline)
        #expect(covered.label(for: .screen) == ViewingScope.screen.rawValue)
        #expect(PanelWindowVisibility.frontmost.allowsOutline)
        #expect(PanelWindowVisibility.frontmost.label(for: .window) == "This window")
        for name in [nil, "?", "  "] {
            #expect(PanelWindowVisibility.covered(app: name).label(for: .window) == "Behind another window")
        }
    }

    @Test func freshInstructionsAreAvailableAfterTakeoverAndStop() {
        #expect(PanelActivity.paused(step: "Open").offersNewInstructions)
        #expect(PanelActivity.stopped(count: 1).offersNewInstructions)
        #expect(!PanelActivity.stopped(count: 1).active)
        #expect(!PanelActivity.acting(step: "Open").offersNewInstructions)
        #expect(!PanelActivity.ready.offersNewInstructions)
    }

    @Test func activityIsExplicitEvenWithoutColorOrSound() {
        #expect(PanelActivity.ready.title == "Ready")
        #expect(PanelActivity.listening(transcript: "", level: 0).title == "Listening")
        #expect(PanelActivity.showing(target: "Notes").title == "Showing")
        #expect(PanelActivity.acting(step: "Open").title == "Acting")
        #expect(PanelActivity.paused(step: "Open").title == "Paused")
    }
}

import Foundation

struct CursorFlightTests {
    @Test func cursorNamesTheStepUntilTheClickAndHidesAtIdle() {
        let flight = CursorFlight(from: .zero, target: CGPoint(x: 20, y: 30), started: .now, travelMs: 40)
        for phase in [AgentCursor.Phase.travel(flight), .acting, .click(started: .now)] {
            #expect(phase.label(step: "Open notes") == "Open notes")
        }
        #expect(AgentCursor.Phase.showMe.label(step: "Notes") == "Notes")
        #expect(AgentCursor.Phase.idle.label(step: "Open notes") == nil)
        #expect(AgentCursor.Phase.paused.label(step: "Open notes") == "SpaceWalk paused")
    }

    @Test func runnerDurationOverridesDistance() {
        let start = Date.now
        let target = CGPoint(x: 4600, y: 500)
        for ms in [0, 21, 1200] {
            let flight = CursorFlight(from: .zero, target: target, started: start, travelMs: ms)
            #expect(flight.duration == Double(ms) / 1000)
            #expect(flight.position(at: start.addingTimeInterval(flight.duration)) == target)
            if ms == 0 { #expect(flight.position(at: start) == target) }
        }
    }

    @MainActor @Test func onlyGuidesAndPausedCursorsCanBeCleared() {
        for phase in [AgentCursor.Phase.acting, .borrowing, .waiting, .paused, .showMe, .idle] {
            let cursor = AgentCursor(point: .zero, phase: phase, clear: {})
            #expect((cursor.clear != nil) == (phase == .paused || phase == .showMe))
        }
    }

    @Test func takeoverSamplesTheRenderedArc() {
        let date = Date(timeIntervalSince1970: 0)
        let flight = CursorFlight(from: CGPoint(x: 0, y: 100), target: CGPoint(x: 1000, y: 100),
                                  started: date, travelMs: 600)
        #expect(flight.duration == 0.6)
        let halfway = flight.position(at: date.addingTimeInterval(0.3))
        #expect(abs(halfway.x - 500) < 0.01)
        #expect(halfway.y < 100)
        #expect(flight.position(at: date, reduceMotion: true) == flight.target)
        #expect(flight.position(at: date.addingTimeInterval(1)) == flight.target)
    }
}
