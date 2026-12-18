import Testing
@testable import JevCore

struct BrowserEditTests {
    @Test func browserSlotsAndCloseScope() {
        #expect(BrowserEditWorkflow.match("Okay, can you show tab number nine?") == .number(.number(9)))
        #expect(BrowserEditWorkflow.match("switch to the Gmail tab") == .title("Gmail"))
        #expect(BrowserEditWorkflow.match("type Pune in the city box") == .fill(label: "city", text: "Pune"))
        #expect(BrowserEditWorkflow.match("close this tab") == .close)
        #expect(BrowserEditWorkflow.match("close this window") == nil)
        #expect(BrowserEditWorkflow.match("quit Chrome") == nil)
        #expect(BrowserEditWorkflow(id: "web.visit", slots: ["domain": "file:///etc/hosts"]) == nil)
    }

    @Test func dictationIsOneLocalAction() async {
        let screen = TypedScreen([])
        let decider = ScriptedDecider([.fail]) { Issue.record("Unexpected model call") }
        let loop = TypedLoop(perception: screen, decider: EverydayDecider(inner: decider)) { pick in
            #expect(pick.candidate.action == .workflow(.dictate("open Notes  then close Chrome, please!")))
            var result = screen.run(pick.candidate, nil, false)
            result.verification.outcome = .verified
            return result
        }
        #expect(await loop.start("take dictation open Notes  then close Chrome, please!") == .done)
        #expect(screen.state.withLock { $0.ran.count } == 1)
    }
}
