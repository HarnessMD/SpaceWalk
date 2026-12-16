import Foundation
import JevCore
import Testing

@Suite struct VoiceContractsTests {
    @Test func defaultsEnforcePushToTalkAndDisableAlwaysListening() {
        let cfg = VoiceModeConfig()
        #expect(cfg.mode == .pushToTalk)
        #expect(cfg.alwaysListeningEnabled == false)
        #expect(cfg.pauseWhenMicInUse == true)
        #expect(cfg.voiceProcessingAEC == true)
        #expect(cfg.effectiveMode == .pushToTalk)
    }

    @Test func alwaysListeningRequiresExplicitOptInFlag() {
        let requestedWithoutFlag = VoiceModeConfig(mode: .alwaysListening, alwaysListeningEnabled: false)
        #expect(requestedWithoutFlag.effectiveMode == .pushToTalk, "flag off must force push-to-talk")

        let optedIn = VoiceModeConfig(mode: .alwaysListening, alwaysListeningEnabled: true)
        #expect(optedIn.effectiveMode == .alwaysListening)
    }

    @Test func voiceTranscriptPreservesVerbatimTextAndBridgesToPhase3Types() throws {
        let raw = "Type Hello, World!  at 10:30"
        let t = VoiceTranscript(
            utteranceId: "u4",
            revision: 2,
            rawText: raw,
            isFinal: true,
            mode: .pushToTalk,
            startedAt: 10.0,
            updatedAt: 11.4
        )
        let roundTrip = try JSONDecoder().decode(VoiceTranscript.self, from: JSONEncoder().encode(t))
        #expect(roundTrip == t)
        #expect(roundTrip.rawText == raw, "rawText must never be normalized")

        let utterance = t.toUtterance(consumedPrefix: "", intentEpoch: 3)
        #expect(utterance.id == "u4")
        #expect(utterance.physicalId == "u4")
        #expect(utterance.revision == 2)
        #expect(utterance.rawText == raw)
        #expect(utterance.isFinal == true)
        #expect(utterance.intentEpoch == 3)

        let rev = t.asTranscriptRevision
        #expect(rev == TranscriptRevision(utteranceId: "u4", text: raw, isFinal: true, at: 11.4))
    }

    @Test func defaultAddresseeCheckerFailsClosedInAlwaysListening() async throws {
        let checker = PushToTalkOnlyAddresseeChecker()

        let ptt = try await checker.isAddressedToAgent(
            AddresseeContext(transcript: "open notes", isFinal: true, mode: .pushToTalk, frontmostAppName: "Finder")
        )
        #expect(ptt.forMe == true)
        #expect(ptt.confidence == 1.0)

        let live = try await checker.isAddressedToAgent(
            AddresseeContext(transcript: "open notes", isFinal: true, mode: .alwaysListening, frontmostAppName: "Finder")
        )
        #expect(live.forMe == false, "always-listening without an addressee model must fail closed")
    }

    @Test func stubModelDescriptorsRecordPermissiveLicencesSizesAndZeroDownloads() {
        let silero = VoiceModelDescriptor.sileroVAD
        #expect(silero.license == "MIT")
        #expect(silero.weightSizeMB == 2.20)
        #expect(silero.downloaded == false)

        let smartTurn = VoiceModelDescriptor.smartTurnV32
        #expect(smartTurn.license == "BSD-2-Clause")
        #expect(smartTurn.weightSizeMB == 8.0)
        #expect(smartTurn.downloaded == false)
    }

    @Test func sileroVADStubDetectsSpeechWithHangoverAndResetsCleanly() async {
        let vad = SileroVADStub(speechThreshold: 0.5, rmsReference: 0.04, hangoverFrames: 2)
        #expect(vad.modelDescriptor == .sileroVAD)

        let quiet = await vad.process(frame: .silence(timestamp: 0.0))
        #expect(!quiet.isSpeech)
        #expect(quiet.probability == 0.0)

        let loud = await vad.process(frame: .tone(amplitude: 0.1, timestamp: 0.032))
        #expect(loud.isSpeech)
        #expect(loud.probability >= 0.5)

        // Two silent frames remain active during hangover, third drops back to non-speech.
        let h1 = await vad.process(frame: .silence(timestamp: 0.064))
        let h2 = await vad.process(frame: .silence(timestamp: 0.096))
        let off = await vad.process(frame: .silence(timestamp: 0.128))
        #expect(h1.isSpeech)
        #expect(h2.isSpeech)
        #expect(!off.isSpeech)

        // Reset clears hangover immediately.
        _ = await vad.process(frame: .tone(amplitude: 0.1, timestamp: 0.160))
        await vad.reset()
        let afterReset = await vad.process(frame: .silence(timestamp: 0.192))
        #expect(!afterReset.isSpeech)
    }

    @Test func smartTurnStubHoldsMidSentenceHesitationsAndCompletesCleanTurns() async {
        let turn = SmartTurnStub(minSilenceMs: 500, hesitationSilenceMs: 1400)
        #expect(turn.modelDescriptor == .smartTurnV32)

        let hesitation = await turn.evaluate(
            TurnEndInput(transcript: "Click the uh", silenceMs: 700, speechDurationMs: 900, audioFramesCount: 28)
        )
        #expect(!hesitation.isComplete, "hesitation pause under 1400 ms should not end the turn")

        let longHesitation = await turn.evaluate(
            TurnEndInput(transcript: "Click the uh", silenceMs: 1500, speechDurationMs: 900, audioFramesCount: 28)
        )
        #expect(longHesitation.isComplete)

        let shortPauseCompletePhrase = await turn.evaluate(
            TurnEndInput(transcript: "Open Notes", silenceMs: 300, speechDurationMs: 700, audioFramesCount: 22)
        )
        #expect(!shortPauseCompletePhrase.isComplete)

        let completed = await turn.evaluate(
            TurnEndInput(transcript: "Open Notes", silenceMs: 650, speechDurationMs: 700, audioFramesCount: 22)
        )
        #expect(completed.isComplete)
        #expect(completed.completeProbability >= 0.65)
    }

    @Test func staticMicUsageObserverReflectsCallState() async {
        let observer = StaticMicUsageObserver(otherAppUsingMic: false)
        #expect(await observer.isAnotherAppUsingMicrophone() == false)
        await observer.setOtherAppUsingMic(true)
        #expect(await observer.isAnotherAppUsingMicrophone() == true)
    }
}
