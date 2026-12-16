import Foundation
import JevCore
import Testing

@Suite struct VoiceContractsTests {
    @Test func defaultsEnforcePushToTalkAndConservativeThreshold() {
        let cfg = VoiceModeConfig()
        #expect(cfg.mode == .pushToTalk)
        #expect(cfg.alwaysListeningEnabled == false)
        #expect(cfg.pauseWhenMicInUse == true)
        #expect(cfg.voiceProcessingAEC == true)
        #expect(cfg.addresseeThreshold == 0.8)
        #expect(cfg.effectiveMode == .pushToTalk)
    }

    @Test func alwaysListeningRequiresExplicitOptInFlag() {
        let requestedWithoutFlag = VoiceModeConfig(mode: .alwaysListening, alwaysListeningEnabled: false)
        #expect(requestedWithoutFlag.effectiveMode == .pushToTalk, "flag off must force push-to-talk")

        let optedIn = VoiceModeConfig(mode: .alwaysListening, alwaysListeningEnabled: true)
        #expect(optedIn.effectiveMode == .alwaysListening)
    }

    @Test func voiceTranscriptPreservesVerbatimTextAndBridgesViaTranscriptRevision() throws {
        let raw = "Type Hello, World!  at 10:30"
        let addressee = AddresseeDecision(forMe: true, confidence: 1.0, reason: "push-to-talk key held")
        let turnEnd = TurnEndDecision(completeProbability: 0.92, isComplete: true, reason: "key released")
        let t = VoiceTranscript(
            utteranceId: "u4",
            revision: 2,
            rawText: raw,
            isFinal: true,
            mode: .pushToTalk,
            startedAt: 10.0,
            updatedAt: 11.4,
            addressee: addressee,
            turnEnd: turnEnd
        )
        let roundTrip = try JSONDecoder().decode(VoiceTranscript.self, from: JSONEncoder().encode(t))
        #expect(roundTrip == t)
        #expect(roundTrip.rawText == raw, "rawText must never be normalized")
        #expect(roundTrip.addressee == addressee)
        #expect(roundTrip.turnEnd == turnEnd)

        // Sole bridge into the core transcript seam (`CommandSession` owns `Utterance` / epochs).
        let rev = t.asTranscriptRevision
        #expect(rev == TranscriptRevision(utteranceId: "u4", text: raw, isFinal: true, at: 11.4))

        // Backward-compatible decode when optional `addressee` / `turnEnd` fields are absent.
        let legacyJSON = """
        {"utteranceId":"u1","revision":1,"rawText":"Open Notes","isFinal":true,"mode":"push_to_talk","startedAt":1.0,"updatedAt":2.0}
        """
        let decoded = try JSONDecoder().decode(VoiceTranscript.self, from: Data(legacyJSON.utf8))
        #expect(decoded.rawText == "Open Notes")
        #expect(decoded.addressee == nil)
        #expect(decoded.turnEnd == nil)
    }

    @Test func defaultAddresseeCheckerFailsClosedInAlwaysListeningAndOnMicInUse() async throws {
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

        let inCall = try await checker.isAddressedToAgent(
            AddresseeContext(transcript: "open notes", isFinal: true, mode: .alwaysListening, otherAppUsingMic: true)
        )
        #expect(inCall.forMe == false)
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

    @Test func smartTurnStubHoldsMidSentenceHesitationsAndDecodesAudioSamples() async throws {
        let turn = SmartTurnStub(minSilenceMs: 500, hesitationSilenceMs: 1400)
        #expect(turn.modelDescriptor == .smartTurnV32)

        let pcmTail = AudioFrame.tone(amplitude: 0.1, sampleCount: 64, timestamp: 0).samples
        let inputWithAudio = TurnEndInput(
            transcript: "Click the uh",
            silenceMs: 700,
            speechDurationMs: 900,
            audioFramesCount: 28,
            audioSamples: pcmTail
        )
        let encoded = try JSONEncoder().encode(inputWithAudio)
        let encodedText = String(decoding: encoded, as: UTF8.self)
        #expect(!encodedText.contains("audioSamples"), "raw PCM audio must never serialize into JSON logs")
        let roundTripped = try JSONDecoder().decode(TurnEndInput.self, from: encoded)
        #expect(roundTripped.audioSamples.isEmpty)
        #expect(inputWithAudio.audioSamples == pcmTail)

        let legacyInputJSON = #"{"transcript":"Open Notes","silenceMs":650,"speechDurationMs":700,"audioFramesCount":22}"#
        let legacyDecoded = try JSONDecoder().decode(TurnEndInput.self, from: Data(legacyInputJSON.utf8))
        #expect(legacyDecoded.audioSamples.isEmpty)

        let hesitation = await turn.evaluate(inputWithAudio)
        #expect(!hesitation.isComplete, "hesitation pause under 1400 ms should not end the turn")

        let longHesitation = await turn.evaluate(
            TurnEndInput(transcript: "Click the uh", silenceMs: 1500, speechDurationMs: 900, audioFramesCount: 28)
        )
        #expect(longHesitation.isComplete)

        let shortPauseCompletePhrase = await turn.evaluate(
            TurnEndInput(transcript: "Open Notes", silenceMs: 300, speechDurationMs: 700, audioFramesCount: 22)
        )
        #expect(!shortPauseCompletePhrase.isComplete)

        let completed = await turn.evaluate(legacyDecoded)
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
