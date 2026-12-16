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
