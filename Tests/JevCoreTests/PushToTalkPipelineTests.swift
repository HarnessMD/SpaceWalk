import Foundation
import JevCore
import Testing

@Suite struct PushToTalkPipelineTests {
    @Test func dropsEverythingWhileKeyIsNotHeld() async {
        let recorder = TranscriptRevisionRecorder()
        let ptt = PushToTalkPipeline(
            onRevision: { await recorder.record($0) },
            onEndUtterance: { id, reason in await recorder.recordEnd(id: id, reason: reason) }
        )

        #expect(await ptt.isHeld == false)
        let ignored1 = await ptt.ingest(segmentText: "open notes", isFinal: false, at: 1.0)
        let ignored2 = await ptt.ingest(segmentText: "delete everything", isFinal: true, at: 1.5)
        #expect(ignored1 == nil)
        #expect(ignored2 == nil)
        #expect(await recorder.revisions.isEmpty)
        #expect(await recorder.endedUtterances.isEmpty)
    }

    @Test func holdAndReleaseEmitsPartialsAndSingleFinalVerbatimRevision() async {
        let recorder = TranscriptRevisionRecorder()
        let ptt = PushToTalkPipeline(
            onRevision: { await recorder.record($0) },
            onEndUtterance: { id, reason in await recorder.recordEnd(id: id, reason: reason) }
        )

        await ptt.pressBegan(at: 10.0)
        #expect(await ptt.isHeld == true)

        let p1 = await ptt.ingest(segmentText: "Type", isFinal: false, at: 10.2)
        let p2 = await ptt.ingest(segmentText: "Type Hello, World!", isFinal: false, at: 10.5)
        #expect(p1?.rawText == "Type")
        #expect(p1?.isFinal == false)
        #expect(p1?.mode == .pushToTalk)
        #expect(p1?.addressee?.forMe == true)
        #expect(p2?.rawText == "Type Hello, World!")
        #expect(p2?.revision == 2)

        let final = await ptt.pressEnded(at: 10.8)
        #expect(await ptt.isHeld == false)
        #expect(final?.rawText == "Type Hello, World!", "rawText must stay verbatim and un-normalized")
        #expect(final?.isFinal == true)
        #expect(final?.mode == .pushToTalk)
        #expect(final?.addressee?.forMe == true)
        #expect(final?.turnEnd?.isComplete == true)
        #expect(final?.startedAt == 10.0)
        #expect(final?.updatedAt == 10.8)

        // Post-release words must be ignored.
        let postRelease = await ptt.ingest(segmentText: "confirm send", isFinal: true, at: 11.0)
        #expect(postRelease == nil)

        let finals = await recorder.finalRevisions
        #expect(finals.count == 1)
        #expect(finals[0] == final?.asTranscriptRevision)
        #expect(await recorder.endedUtterances == [.init(id: "u0", reason: "push_to_talk_release")])
    }

    @Test func carryOverBleedFromPriorHoldDoesNotLeakIntoNextHold() async {
        let ptt = PushToTalkPipeline()

        await ptt.pressBegan(at: 1.0)
        _ = await ptt.ingest(segmentText: "open notes", isFinal: false, at: 1.2)
        let first = await ptt.pressEnded(at: 1.4)
        #expect(first?.rawText == "open notes")

        // Next hold begins while recognizer echoes the prior unfinalized prefix ahead of new words.
        await ptt.pressBegan(at: 2.0)
        _ = await ptt.ingest(segmentText: "open notes scroll down", isFinal: true, at: 2.2)
        let second = await ptt.pressEnded(at: 2.5)
        #expect(second?.rawText == "scroll down")
        #expect(second?.utteranceId == "u1")
    }

    @Test func emptyHoldEmitsNoRevision() async {
        let recorder = TranscriptRevisionRecorder()
        let ptt = PushToTalkPipeline(
            onRevision: { await recorder.record($0) },
            onEndUtterance: { id, reason in await recorder.recordEnd(id: id, reason: reason) }
        )

        await ptt.pressBegan(at: 5.0)
        let final = await ptt.pressEnded(at: 5.5)
        #expect(final == nil)
        #expect(await recorder.revisions.isEmpty)
        #expect(await recorder.endedUtterances == [.init(id: "u0", reason: "push_to_talk_empty")])
    }

    @Test func cancelClosesHoldWithoutEmittingFinal() async {
        let recorder = TranscriptRevisionRecorder()
        let ptt = PushToTalkPipeline(
            onRevision: { await recorder.record($0) },
            onEndUtterance: { id, reason in await recorder.recordEnd(id: id, reason: reason) }
        )

        await ptt.pressBegan(at: 3.0)
        _ = await ptt.ingest(segmentText: "delete", isFinal: false, at: 3.2)
        await ptt.cancel(reason: "escape_pressed")
        #expect(await ptt.isHeld == false)
        #expect(await recorder.finalRevisions.isEmpty)
        #expect(await recorder.endedUtterances == [.init(id: "u0", reason: "escape_pressed")])
    }
}
