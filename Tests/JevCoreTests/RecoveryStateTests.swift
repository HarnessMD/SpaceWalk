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
                #expect(SpokenCommand.request(in: phrase, recentRequest: true) != nil)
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

extension RecoveryStateTests {
    @Test func handsFreeFollowUps() {
        #expect(!ActionRunner.acceptsFollowUp(open: 0, ended: nil, now: 0))
        #expect(ActionRunner.acceptsFollowUp(open: 1, ended: nil, now: 100))
        #expect(ActionRunner.acceptsFollowUp(open: 0, ended: 1, now: 11))
        #expect(!ActionRunner.acceptsFollowUp(open: 0, ended: 1, now: 11.01))
        for phrase in ["that's wrong", "put it back", "take that back", "no not that", "back", "close",
                       "more", "try again", "carry on", "show that again", "please close that"] {
            #expect(SpokenCommand.request(in: phrase) == nil)
            #expect(SpokenCommand.request(in: phrase, recentRequest: true) != nil)
            #expect(SpokenCommand.request(in: "SpaceWalk " + phrase) == phrase)
            #expect(SpokenCommand.request(in: phrase + " SpaceWalk") != nil)
        }
        for phrase in ["undo", "redo", "go back", "stop"] {
            #expect(SpokenCommand.request(in: phrase) == phrase)
        }
    }
}
