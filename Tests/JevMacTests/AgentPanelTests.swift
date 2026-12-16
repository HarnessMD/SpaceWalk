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
