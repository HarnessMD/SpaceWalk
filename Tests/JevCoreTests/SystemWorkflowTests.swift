import Testing
@testable import JevCore

struct SystemWorkflowTests {
    @Test func systemSlotsAndLocalRouting() async {
        #expect(SystemWorkflow.match("Okay, could you set volume to forty percent?") == .volume(40))
        #expect(SystemWorkflow.match("turn on Do Not Disturb for an hour") == .timed("Do Not Disturb", 3600))
        #expect(SystemWorkflow(id: "sys.volume", slots: ["percent": "101"]) == nil)
        #expect(SystemWorkflow(id: "sys.sleep", slots: ["app": "Mail"]) == nil)
        let screen = TypedScreen([])
        let decider = ScriptedDecider([.fail]) { Issue.record("Unexpected decider call") }
        let loop = TypedLoop(perception: screen, decider: EverydayDecider(inner: decider)) { pick in
            #expect(pick.candidate.action == .systemWorkflow(.wifi(.off)))
            return screen.run(pick.candidate, nil, false, status: .failed, detail: "Unavailable.")
        }
        #expect(await loop.start("turn off Wi-Fi") == .failed("Unavailable."))
        #expect(screen.state.withLock { $0.ran.count } == 1)
    }

    @Test func otherFamiliesRoundTrip() {
        let examples: [(String, SystemWorkflow)] = [
            ("bring Project Plan to the front", .window("Project Plan")),
            ("show my Slack conversation with Lee", .dm("Lee")),
            ("find Slack messages about Q1", .search("Q1")),
            ("could you find receipts using Spotlight?", .query("receipts")),
            ("go to wifi settings", .pane("wifi")),
            ("show me Displays in System Settings", .pane("Displays")),
            ("screenshot the window called Demo", .captureWindow("Demo")),
            ("paste and match style", .plain)
        ]
        for (words, expected) in examples {
            #expect(SystemWorkflow.match(words) == expected)
            #expect(SystemWorkflow(id: expected.id, slots: expected.slots) == expected)
        }
        #expect(SystemWorkflow.match("open Chrome settings") == nil)
        #expect(SystemWorkflow(id: "settings.pane", slots: ["pane": "Chrome"]) == nil)
        #expect(SystemWorkflow.match("close this tab") == nil)
        #expect(SystemWorkflow.match("type lock my Mac") == nil)
    }
}
