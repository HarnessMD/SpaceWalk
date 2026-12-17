import Testing
@testable import JevCore

struct AgentCursorStateTests {
    @Test func theLabelIsCappedAtFortyCharacters() {
        let long = AgentCursorState(.showing, label: "Click " + String(repeating: "x", count: 60))
        #expect(long.label?.count == AgentCursorState.labelLimit)
        #expect(long.label?.hasSuffix("…") == true)
        #expect(AgentCursorState(.acting, label: "Click Export").label == "Click Export")
        #expect(AgentCursorState(.acting).label == nil)
    }
}

struct ConfirmationSeamTests {
    @Test func theActionKindComesFromTheActionTypeOnly() {
        #expect(ConfirmationActionKind(.clickElement(elementId: "e1")) == .click)
        #expect(ConfirmationActionKind(.typeText(text: "hi")) == .type)
        #expect(ConfirmationActionKind(.pressEnter) == .pressReturn)
        #expect(ConfirmationActionKind(.menuItem(id: "m1", path: "File › Share…")) == .chooseMenuItem)
        #expect(ConfirmationActionKind(.openSite(url: "https://example.com", label: "Example")) == .openLink)
        #expect(ConfirmationActionKind(.openApp(bundleId: "com.apple.Notes", name: "Notes")) == .openApp)
    }
}
