import Testing
@testable import JevMac

struct AgentPanelTests {
    @Test func activityIsExplicitEvenWithoutColorOrSound() {
        #expect(PanelActivity.ready.title == "Ready")
        #expect(PanelActivity.listening(transcript: "", level: 0).title == "Listening")
        #expect(PanelActivity.acting(step: "Open").title == "Acting")
        #expect(PanelActivity.paused(step: "Open").title == "Paused")
    }
}

import Foundation

struct CursorFlightTests {
    @Test func takeoverSamplesTheRenderedArc() {
        let date = Date(timeIntervalSince1970: 0)
        let flight = CursorFlight(from: CGPoint(x: 0, y: 100), target: CGPoint(x: 1000, y: 100),
                                  started: date, screenWidth: 1000)
        #expect(flight.duration == 0.6)
        let halfway = flight.position(at: date.addingTimeInterval(0.3))
        #expect(abs(halfway.x - 500) < 0.01)
        #expect(halfway.y < 100)
        #expect(flight.position(at: date, reduceMotion: true) == flight.target)
        #expect(flight.position(at: date.addingTimeInterval(1)) == flight.target)
    }
}
