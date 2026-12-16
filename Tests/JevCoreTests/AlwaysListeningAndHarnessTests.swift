import Foundation
import JevCore
import Testing

@Suite struct AlwaysListeningAndHarnessTests {
    @Test func alwaysListeningIsInertWhenFlagIsOff() async {
        let recorder = TranscriptRevisionRecorder()
        let cfg = VoiceModeConfig(mode: .alwaysListening, alwaysListeningEnabled: false)
        let pipeline = AlwaysListeningPipeline(
            config: cfg,
            addressee: AlwaysAcceptAddresseeChecker(),
            onRevision: { await recorder.record($0) }
        )

        #expect(await pipeline.isEnabled == false)
        _ = await pipeline.process(frame: .tone(amplitude: 0.2, timestamp: 0.0))
        let accepted = await pipeline.ingestTranscript("Open Notes", isFinal: true, at: 0.3)
        let flushed = await pipeline.flushTurnIfReady(at: 1.5, silenceMs: 1000)

        #expect(accepted == false)
        #expect(flushed == nil)
        #expect(await recorder.revisions.isEmpty)
        let stats = await pipeline.stats
        #expect(stats.droppedFlagDisabled >= 2)
    }

    @Test func callAwarenessGuardPausesAlwaysListeningWhenAnotherAppHoldsMic() async {
        let recorder = TranscriptRevisionRecorder()
        let mic = StaticMicUsageObserver(otherAppUsingMic: true)
        let cfg = VoiceModeConfig(mode: .alwaysListening, alwaysListeningEnabled: true, pauseWhenMicInUse: true)
        let pipeline = AlwaysListeningPipeline(
            config: cfg,
            addressee: AlwaysAcceptAddresseeChecker(),
            micObserver: mic,
            onRevision: { await recorder.record($0) }
        )

        let vadDuringCall = await pipeline.process(frame: .tone(amplitude: 0.25, timestamp: 0.0))
        let ingestedDuringCall = await pipeline.ingestTranscript("Open Notes", isFinal: true, at: 0.2)
        #expect(vadDuringCall == nil)
        #expect(ingestedDuringCall == false)
        #expect(await pipeline.pausedForCall == true)
        #expect(await recorder.revisions.isEmpty)

        // Call ends -> always-listening resumes cleanly.
        await mic.setOtherAppUsingMic(false)
        let vadAfterCall = await pipeline.process(frame: .tone(amplitude: 0.25, timestamp: 1.0))
        #expect(vadAfterCall?.isSpeech == true)
        #expect(await pipeline.pausedForCall == false)
        #expect(await pipeline.stats.droppedMicInUse >= 2)
    }

    @Test func smartTurnHoldsMidSentencePauseReceivesPCMTailAndAttachesVerdicts() async {
        let recorder = TranscriptRevisionRecorder()
        let capturingTurn = AudioCapturingTurnDetector(inner: SmartTurnStub(minSilenceMs: 500, hesitationSilenceMs: 1400))
        let cfg = VoiceModeConfig(mode: .alwaysListening, alwaysListeningEnabled: true)
        let pipeline = AlwaysListeningPipeline(
            config: cfg,
            vad: SileroVADStub(hangoverFrames: 0),
            turnDetector: capturingTurn,
            addressee: AlwaysAcceptAddresseeChecker(),
            onRevision: { await recorder.record($0) }
        )

        // User says "Click the uh" and pauses for 700 ms -> Smart Turn holds turn open.
        _ = await pipeline.process(frame: .tone(amplitude: 0.2, timestamp: 0.0))
        _ = await pipeline.ingestTranscript("Click the uh", isFinal: false, at: 0.032)
        _ = await pipeline.process(frame: .silence(timestamp: 0.064))
        let midPause = await pipeline.flushTurnIfReady(at: 0.764, silenceMs: 700)
        #expect(midPause == nil, "mid-sentence hesitation must not prematurely end the turn")
        #expect(await pipeline.stats.turnsHeldIncomplete >= 1)
        #expect(await recorder.revisions.isEmpty)

        // User completes the sentence and goes quiet for 700 ms -> completes and bridges via TranscriptRevision.
        _ = await pipeline.process(frame: .tone(amplitude: 0.2, timestamp: 0.800))
        _ = await pipeline.ingestTranscript("Click the Export button", isFinal: false, at: 0.832)
        _ = await pipeline.process(frame: .silence(timestamp: 0.864))
        let completed = await pipeline.flushTurnIfReady(at: 1.564, silenceMs: 700)
        #expect(completed?.rawText == "Click the Export button")
        #expect(completed?.mode == .alwaysListening)
        #expect(completed?.isFinal == true)
        #expect(completed?.addressee?.forMe == true)
        #expect(completed?.turnEnd?.isComplete == true)
        #expect(await capturingTurn.lastAudioSampleCount == AudioFrame.sileroFrameSamples * 2)
        #expect(await recorder.finalRevisions == [completed!.asTranscriptRevision])
    }

    @Test func addresseeHookFiltersBackgroundTalkAndErrorsFailClosed() async {
        let captured = ContextCapturingAddresseeChecker(forMe: false, confidence: 0.92)
        let recorder = TranscriptRevisionRecorder()
        let cfg = VoiceModeConfig(mode: .alwaysListening, alwaysListeningEnabled: true)
        let pipeline = AlwaysListeningPipeline(
            config: cfg,
            vad: SileroVADStub(hangoverFrames: 0),
            addressee: captured,
            onRevision: { await recorder.record($0) }
        )
        await pipeline.setContext(frontmostAppName: "Safari", frontmostAppBundleId: "com.apple.Safari", lastAgentTurnAt: 1.0)

        _ = await pipeline.process(frame: .tone(amplitude: 0.2, timestamp: 5.0))
        _ = await pipeline.ingestTranscript("confirm the dinner plans", isFinal: false, at: 5.1)
        _ = await pipeline.process(frame: .silence(timestamp: 5.2))
        let rejected = await pipeline.flushTurnIfReady(at: 6.0, silenceMs: 800)

        #expect(rejected == nil)
        #expect(await recorder.revisions.isEmpty)
        let ctx = await captured.lastContext
        #expect(ctx?.transcript == "confirm the dinner plans")
        #expect(ctx?.frontmostAppName == "Safari")
        #expect(ctx?.frontmostAppBundleId == "com.apple.Safari")
        #expect(ctx?.mode == .alwaysListening)
        #expect(ctx?.otherAppUsingMic == false)

        // Confidence below the 0.80 default threshold is also rejected.
        let lowConfidence = AlwaysListeningPipeline(
            config: cfg,
            vad: SileroVADStub(hangoverFrames: 0),
            addressee: ContextCapturingAddresseeChecker(forMe: true, confidence: 0.65),
            onRevision: { await recorder.record($0) }
        )
        _ = await lowConfidence.process(frame: .tone(amplitude: 0.2, timestamp: 8.0))
        _ = await lowConfidence.ingestTranscript("maybe open notes", isFinal: false, at: 8.1)
        _ = await lowConfidence.process(frame: .silence(timestamp: 8.2))
        #expect(await lowConfidence.flushTurnIfReady(at: 9.0, silenceMs: 800) == nil)
        #expect(await recorder.revisions.isEmpty)

        // Throwing addressee checker must fail closed.
        let throwingPipeline = AlwaysListeningPipeline(
            config: cfg,
            vad: SileroVADStub(hangoverFrames: 0),
            addressee: ThrowingAddresseeChecker(),
            onRevision: { await recorder.record($0) }
        )
        _ = await throwingPipeline.process(frame: .tone(amplitude: 0.2, timestamp: 10.0))
        _ = await throwingPipeline.ingestTranscript("delete file", isFinal: false, at: 10.1)
        _ = await throwingPipeline.process(frame: .silence(timestamp: 10.2))
        let onError = await throwingPipeline.flushTurnIfReady(at: 11.0, silenceMs: 800)
        #expect(onError == nil)
        #expect(await throwingPipeline.stats.addresseeErrors == 1)
        #expect(await recorder.revisions.isEmpty)
    }

    @Test func thirtyMinuteBackgroundTalkHasZeroFalseTriggersInDefaultPushToTalkMode() async {
        let report = await NoFalseTriggerHarness.run(
            scenario: .thirtyMinuteBackgroundTalk(),
            config: VoiceModeConfig() // default: push-to-talk, alwaysListeningEnabled = false
        )
        #expect(report.mode == .pushToTalk)
        #expect(report.alwaysListeningFlagEnabled == false)
        #expect(report.totalDurationSeconds >= 1_800.0)
        #expect(report.framesProcessed == 56_250)
        #expect(report.falseTriggerCount == 0)
        #expect(report.positiveControlPassed == true)
        #expect(report.passed == true)
    }

    @Test func thirtyMinuteBackgroundTalkHasZeroFalseTriggersInOptInAlwaysListeningMode() async {
        let cfg = VoiceModeConfig(mode: .alwaysListening, alwaysListeningEnabled: true, pauseWhenMicInUse: true)
        let report = await NoFalseTriggerHarness.run(
            scenario: .thirtyMinuteBackgroundTalk(),
            config: cfg,
            vad: SileroVADStub(),
            turnDetector: SmartTurnStub(),
            addressee: PushToTalkOnlyAddresseeChecker()
        )
        #expect(report.mode == .alwaysListening)
        #expect(report.alwaysListeningFlagEnabled == true)
        #expect(report.totalDurationSeconds >= 1_800.0)
        #expect(report.framesProcessed == 56_250)
        #expect(report.speechSegmentsDetected > 50, "VAD must actually detect the background speech segments")
        #expect(report.turnsEvaluated > 50, "Smart Turn must actually evaluate silence gaps")
        #expect(report.turnsHeldIncomplete > 0, "Smart Turn must catch mid-sentence hesitations")
        #expect(report.droppedMicInUse > 0, "call-awareness guard must pause during Zoom/Meet windows")
        #expect(report.addresseeChecksRun > 50, "addressee hook must inspect completed turns")
        #expect(report.addresseeRejected == report.addresseeChecksRun)
        #expect(report.falseTriggerCount == 0)
        #expect(report.positiveControlPassed == true)
        #expect(report.passed == true)
        #expect(report.markdownSummary.contains("PASS"))
    }
}

private struct AlwaysAcceptAddresseeChecker: AddresseeChecking {
    func isAddressedToAgent(_ context: AddresseeContext) async throws -> AddresseeDecision {
        AddresseeDecision(forMe: true, confidence: 0.99, reason: "test accept")
    }
}

private actor ContextCapturingAddresseeChecker: AddresseeChecking {
    private let forMe: Bool
    private let confidence: Double
    private(set) var lastContext: AddresseeContext?

    init(forMe: Bool, confidence: Double) {
        self.forMe = forMe
        self.confidence = confidence
    }

    func isAddressedToAgent(_ context: AddresseeContext) async throws -> AddresseeDecision {
        lastContext = context
        return AddresseeDecision(forMe: forMe, confidence: confidence, reason: "captured")
    }
}

private actor AudioCapturingTurnDetector: TurnEndingDetecting {
    nonisolated let modelDescriptor: VoiceModelDescriptor = .smartTurnV32
    private let inner: SmartTurnStub
    private(set) var lastAudioSampleCount = 0

    init(inner: SmartTurnStub) { self.inner = inner }

    func evaluate(_ input: TurnEndInput) async -> TurnEndDecision {
        lastAudioSampleCount = input.audioSamples.count
        return await inner.evaluate(input)
    }

    func reset() async { await inner.reset() }
}

private struct ThrowingAddresseeChecker: AddresseeChecking {
    struct SimulatedFailure: Error {}
    func isAddressedToAgent(_ context: AddresseeContext) async throws -> AddresseeDecision {
        throw SimulatedFailure()
    }
}
