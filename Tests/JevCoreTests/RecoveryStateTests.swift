import Foundation
import Testing
@testable import JevCore

struct RecoveryStateTests {
    @Test func neverMindStops() {
        for phrase in ["never mind", "nevermind", "SpaceWalk, never mind"] {
            #expect(RecoveryCommand.parse(phrase) == .stop)
            #expect(SpokenCommand.isStop(phrase))
        }
    }

    @Test func testWholePhrases() {
        for (command, phrases) in [(RecoveryCommand.more, ["more", "thoda aur"]),
                                   (.retry, ["try again", "dobara try karo"]),
                                   (.showAgain, ["show that again", "phir se dikhao"]),
                                   (.carryOn, ["carry on", "aage badho"])] {
            for phrase in phrases {
                #expect(RecoveryCommand.parse(phrase) == command)
                #expect(SpokenCommand.request(in: phrase) != nil)
                #expect(RecoveryCommand.parse("type " + phrase) == nil)
            }
        }
    }

    @Test func testRepeatRemembersOnlyScrollOrVolume() {
        var state = RecoveryState()
        state.remember(.systemWorkflow(.adjust(.down)))
        state.remember(.pressEnter)
        #expect(state.more == .systemWorkflow(.adjust(.down)))
        state.remember(.workflow(.scroll(.up)))
        #expect(state.more == .workflow(.scroll(.up)))
    }

    @Test func testRetry() {
        var state = RecoveryState()
        state.begin("open calendar")
        state.finish(.timedOut)
        let retry = state.take(.retry)
        #expect(retry == "open calendar")
        for goal in ["send email", "pay now", "delete file"] {
            state.begin(goal)
            state.finish(.timedOut)
            #expect(state.take(.retry) == nil)
        }
        state.begin("do it")
        state.attempt(.pressEnter, irreversible: true)
        state.finish(.timedOut)
        #expect(state.take(.retry) == nil)
    }

    @Test func testUnstartedTailOnlyOnce() {
        var state = RecoveryState()
        state.begin("open calendar then scroll down")
        state.stage(["open calendar", "scroll down"][...])
        state.attempt(.pressEnter, irreversible: true)
        state.attempt(.pressEnter, irreversible: true)
        state.finish(.cancelled)
        #expect(state.take(.carryOn) == "scroll down")
        #expect(state.take(.carryOn) == nil)
    }
}
