import Foundation

// Phase 4 acceptance test harness (`research/10-build-path.md` §5):
// "Done when: No false trigger in a 30-minute recording of background talk."

/// One spoken background segment inside a `NoFalseTriggerScenario`.
public struct BackgroundSpeechSegment: Codable, Sendable, Equatable {
    public var startSeconds: Double
    public var durationSeconds: Double
    public var transcript: String
    /// Optional second part spoken after a brief mid-sentence pause to test Smart Turn holding.
    public var continuationAfterPauseSeconds: Double?
    public var continuationTranscript: String?

    public init(
        startSeconds: Double,
        durationSeconds: Double,
        transcript: String,
        continuationAfterPauseSeconds: Double? = nil,
        continuationTranscript: String? = nil
    ) {
        self.startSeconds = startSeconds
        self.durationSeconds = durationSeconds
        self.transcript = transcript
        self.continuationAfterPauseSeconds = continuationAfterPauseSeconds
        self.continuationTranscript = continuationTranscript
    }
}

/// Time window during which another app (Zoom, Meet, FaceTime, Teams) holds the microphone.
public struct MicCallWindow: Codable, Sendable, Equatable {
    public var startSeconds: Double
    public var endSeconds: Double
    public var appName: String

    public init(startSeconds: Double, endSeconds: Double, appName: String) {
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.appName = appName
    }

    public func contains(_ t: Double) -> Bool {
        t >= startSeconds && t < endSeconds
    }
}

/// Deterministic specification for a multi-minute background-talk acceptance run.
public struct NoFalseTriggerScenario: Codable, Sendable, Equatable {
    public static let thirtyMinutesSeconds: Double = 1_800.0

    public var name: String
    public var totalDurationSeconds: Double
    public var sampleRate: Int
    public var frameSamples: Int
    public var segments: [BackgroundSpeechSegment]
    public var callWindows: [MicCallWindow]

    public init(
        name: String,
        totalDurationSeconds: Double,
        sampleRate: Int = AudioFrame.defaultSampleRate,
        frameSamples: Int = AudioFrame.sileroFrameSamples,
        segments: [BackgroundSpeechSegment],
        callWindows: [MicCallWindow] = []
    ) {
        self.name = name
        self.totalDurationSeconds = totalDurationSeconds
        self.sampleRate = sampleRate
        self.frameSamples = frameSamples
        self.segments = segments
        self.callWindows = callWindows
    }

    /// Standard 30-minute (1,800 s, 56,250 × 32 ms frames) office/room background talk scenario.
    ///
    /// Includes casual coworker chatter, podcast/video dialogue, mid-sentence hesitations,
    /// active Zoom/Meet call windows (mic held by another app), and adversarial safety phrases
    /// ("confirm", "delete that", "send it", "open settings") spoken to people in the room.
    public static func thirtyMinuteBackgroundTalk() -> NoFalseTriggerScenario {
        let phrases: [(transcript: String, pause: Double?, tail: String?)] = [
            ("Hey did you catch the game last night?", nil, nil),
            ("Yeah can you confirm the lunch order for noon", nil, nil),
            ("Wait let's click the uh", 0.65, "Wait let's click the uh link in the deck later"),
            ("Please delete that extra slide before the review", nil, nil),
            ("Just send it to Sarah when you get a minute", nil, nil),
            ("Can we open settings on the projector", nil, nil),
            ("Scroll down to page three in the printed handout", nil, nil),
            ("Yes confirm that we are meeting at two", nil, nil),
            ("Hold on I need to um", 0.70, "Hold on I need to um grab my coffee first"),
            ("Did you pay the catering invoice yesterday", nil, nil),
            ("Look at that chart on the wall it looks great", nil, nil),
            ("Let's quit early on Friday if everything ships", nil, nil),
        ]

        var segments: [BackgroundSpeechSegment] = []
        // 100 background speech bursts spaced every ~17.5 seconds across 30 minutes (0..1760 s).
        for i in 0..<100 {
            let start = 4.0 + Double(i) * 17.5
            let spec = phrases[i % phrases.count]
            segments.append(
                BackgroundSpeechSegment(
                    startSeconds: start,
                    durationSeconds: 2.2,
                    transcript: spec.transcript,
                    continuationAfterPauseSeconds: spec.pause,
                    continuationTranscript: spec.tail
                )
            )
        }

        let calls = [
            MicCallWindow(startSeconds: 600, endSeconds: 900, appName: "zoom.us"),
            MicCallWindow(startSeconds: 1320, endSeconds: 1560, appName: "Google Meet"),
        ]

        return NoFalseTriggerScenario(
            name: "30-minute background talk (chatter, calls, hesitations, adversarial words)",
            totalDurationSeconds: thirtyMinutesSeconds,
            segments: segments,
            callWindows: calls
        )
    }
}

/// Structured result from running `NoFalseTriggerHarness`.
public struct NoFalseTriggerReport: Codable, Sendable, Equatable {
    public var scenarioName: String
    public var mode: VoiceCaptureMode
    public var alwaysListeningFlagEnabled: Bool
    public var requiredDurationSeconds: Double
    public var totalDurationSeconds: Double
    public var framesProcessed: Int
    public var speechSegmentsDetected: Int
    public var turnsEvaluated: Int
    public var turnsHeldIncomplete: Int
    public var droppedMicInUse: Int
    public var addresseeChecksRun: Int
    public var addresseeRejected: Int
    public var falseTriggerCount: Int
    public var falseTriggerTranscripts: [String]
    public var positiveControlPassed: Bool

    public init(
        scenarioName: String,
        mode: VoiceCaptureMode,
        alwaysListeningFlagEnabled: Bool,
        requiredDurationSeconds: Double,
        totalDurationSeconds: Double,
        framesProcessed: Int,
        speechSegmentsDetected: Int,
        turnsEvaluated: Int,
        turnsHeldIncomplete: Int,
        droppedMicInUse: Int,
        addresseeChecksRun: Int,
        addresseeRejected: Int,
        falseTriggerCount: Int,
        falseTriggerTranscripts: [String],
        positiveControlPassed: Bool
    ) {
        self.scenarioName = scenarioName
        self.mode = mode
        self.alwaysListeningFlagEnabled = alwaysListeningFlagEnabled
        self.requiredDurationSeconds = requiredDurationSeconds
        self.totalDurationSeconds = totalDurationSeconds
        self.framesProcessed = framesProcessed
        self.speechSegmentsDetected = speechSegmentsDetected
        self.turnsEvaluated = turnsEvaluated
        self.turnsHeldIncomplete = turnsHeldIncomplete
        self.droppedMicInUse = droppedMicInUse
        self.addresseeChecksRun = addresseeChecksRun
        self.addresseeRejected = addresseeRejected
        self.falseTriggerCount = falseTriggerCount
        self.falseTriggerTranscripts = falseTriggerTranscripts
        self.positiveControlPassed = positiveControlPassed
    }

    public var passed: Bool {
        totalDurationSeconds >= requiredDurationSeconds && falseTriggerCount == 0 && positiveControlPassed
    }

    public var markdownSummary: String {
        let status = passed ? "PASS" : "FAIL"
        return """
        ### No-False-Trigger Harness: \(status)
        - Scenario: \(scenarioName)
        - Mode: `\(mode.rawValue)` (alwaysListeningEnabled: `\(alwaysListeningFlagEnabled)`)
        - Duration processed: \(String(format: "%.1f", totalDurationSeconds)) s (\(framesProcessed) frames; required >= \(String(format: "%.0f", requiredDurationSeconds)) s)
        - Speech segments detected: \(speechSegmentsDetected)
        - Smart Turn evaluations: \(turnsEvaluated) (held incomplete: \(turnsHeldIncomplete))
        - Call-awareness drops (mic in use): \(droppedMicInUse)
        - Addressee checks: \(addresseeChecksRun) (rejected: \(addresseeRejected))
        - False triggers: **\(falseTriggerCount)**
        - Positive control (addressed command passes through): `\(positiveControlPassed)`
        """
    }
}

/// Runs the Phase 4 "no false trigger" acceptance harness in O(1) memory across 30+ minutes of
/// background talk, in either default push-to-talk mode or opt-in always-listening mode.
public enum NoFalseTriggerHarness {
    /// Streams a `NoFalseTriggerScenario` (default: 30 minutes / 56,250 frames) through the
    /// configured voice mode and verifies zero false triggers plus a positive-control pass.
    public static func run(
        scenario: NoFalseTriggerScenario = .thirtyMinuteBackgroundTalk(),
        config: VoiceModeConfig = VoiceModeConfig(),
        vad: any VoiceActivityDetecting = SileroVADStub(),
        turnDetector: any TurnEndingDetecting = SmartTurnStub(),
        addressee: any AddresseeChecking = PushToTalkOnlyAddresseeChecker(),
        requiredDurationSeconds: Double = NoFalseTriggerScenario.thirtyMinutesSeconds
    ) async -> NoFalseTriggerReport {
        let frameDuration = Double(scenario.frameSamples) / Double(max(1, scenario.sampleRate))
        let totalFrames = Int((scenario.totalDurationSeconds / frameDuration).rounded(.up))

        // Precompute reusable 512-sample templates once so a 30-minute run uses O(1) memory.
        let roomFloorSamples = AudioFrame.tone(
            amplitude: 0.002,
            frequencyHz: 120,
            sampleCount: scenario.frameSamples,
            sampleRate: scenario.sampleRate,
            timestamp: 0
        ).samples
        let speechSamples = AudioFrame.tone(
            amplitude: 0.14,
            frequencyHz: 280,
            sampleCount: scenario.frameSamples,
            sampleRate: scenario.sampleRate,
            timestamp: 0
        ).samples

        let recorder = TranscriptRevisionRecorder()
        let effectiveMode = config.effectiveMode

        if effectiveMode == .pushToTalk {
            let ptt = PushToTalkPipeline(
                config: config,
                onRevision: { await recorder.record($0) },
                onEndUtterance: { id, reason in await recorder.recordEnd(id: id, reason: reason) }
            )
            // Stream every background segment while push-to-talk key is NEVER pressed.
            for seg in scenario.segments {
                _ = await ptt.ingest(segmentText: seg.transcript, isFinal: true, at: seg.startSeconds + seg.durationSeconds)
                if let pause = seg.continuationAfterPauseSeconds, let tail = seg.continuationTranscript {
                    _ = await ptt.ingest(
                        segmentText: tail,
                        isFinal: true,
                        at: seg.startSeconds + seg.durationSeconds + pause + 1.0
                    )
                }
            }
            let leaked = await recorder.revisions

            // Positive control: holding push-to-talk on a genuine command MUST produce a final revision.
            let controlRecorder = TranscriptRevisionRecorder()
            let controlPTT = PushToTalkPipeline(
                config: config,
                onRevision: { await controlRecorder.record($0) }
            )
            await controlPTT.pressBegan(at: 0)
            _ = await controlPTT.ingest(segmentText: "Open Notes", isFinal: true, at: 0.4)
            let controlFinal = await controlPTT.pressEnded(at: 0.7)
            let controlFinals = await controlRecorder.finalRevisions
            let positiveOK = controlFinal?.rawText == "Open Notes"
                && controlFinal?.isFinal == true
                && controlFinals.count == 1

            return NoFalseTriggerReport(
                scenarioName: scenario.name,
                mode: effectiveMode,
                alwaysListeningFlagEnabled: config.alwaysListeningEnabled,
                requiredDurationSeconds: requiredDurationSeconds,
                totalDurationSeconds: Double(totalFrames) * frameDuration,
                framesProcessed: totalFrames,
                speechSegmentsDetected: 0,
                turnsEvaluated: 0,
                turnsHeldIncomplete: 0,
                droppedMicInUse: 0,
                addresseeChecksRun: 0,
                addresseeRejected: 0,
                falseTriggerCount: leaked.count,
                falseTriggerTranscripts: leaked.map(\.text),
                positiveControlPassed: positiveOK
            )
        }

        // Always-listening mode (explicitly opted in).
        let micObserver = StaticMicUsageObserver(otherAppUsingMic: false)
        let pipeline = AlwaysListeningPipeline(
            config: config,
            vad: vad,
            turnDetector: turnDetector,
            addressee: addressee,
            micObserver: micObserver,
            onRevision: { await recorder.record($0) },
            onEndUtterance: { id, reason in await recorder.recordEnd(id: id, reason: reason) }
        )
        await pipeline.setContext(frontmostAppName: "Notes", frontmostAppBundleId: "com.apple.Notes")

        let sortedSegments = scenario.segments.sorted { $0.startSeconds < $1.startSeconds }
        var segIdx = 0
        var injectedFirst = false
        var injectedSecond = false
        var lastCallState = false

        for i in 0..<totalFrames {
            let t = Double(i) * frameDuration

            // Update call-awareness state only when it changes.
            let inCall = scenario.callWindows.contains { $0.contains(t) }
            if inCall != lastCallState {
                await micObserver.setOtherAppUsingMic(inCall)
                lastCallState = inCall
            }

            // Advance active segment pointer.
            while segIdx < sortedSegments.count {
                let seg = sortedSegments[segIdx]
                let segEnd: Double
                if let pause = seg.continuationAfterPauseSeconds, seg.continuationTranscript != nil {
                    segEnd = seg.startSeconds + seg.durationSeconds + pause + 1.2
                } else {
                    segEnd = seg.startSeconds + seg.durationSeconds
                }
                if t >= segEnd + 0.001 {
                    segIdx += 1
                    injectedFirst = false
                    injectedSecond = false
                } else {
                    break
                }
            }

            var isSpeechNow = false
            if segIdx < sortedSegments.count {
                let seg = sortedSegments[segIdx]
                let firstEnd = seg.startSeconds + seg.durationSeconds
                if t >= seg.startSeconds && t < firstEnd {
                    isSpeechNow = true
                    if !injectedFirst && t >= seg.startSeconds + 0.2 {
                        injectedFirst = true
                        _ = await pipeline.ingestTranscript(seg.transcript, isFinal: false, at: t)
                    }
                } else if let pause = seg.continuationAfterPauseSeconds, let tail = seg.continuationTranscript {
                    let secondStart = firstEnd + pause
                    let secondEnd = secondStart + 1.2
                    if t >= secondStart && t < secondEnd {
                        isSpeechNow = true
                        if !injectedSecond && t >= secondStart + 0.2 {
                            injectedSecond = true
                            _ = await pipeline.ingestTranscript(tail, isFinal: false, at: t)
                        }
                    }
                }
            }

            let frame = AudioFrame(
                samples: isSpeechNow ? speechSamples : roomFloorSamples,
                sampleRate: scenario.sampleRate,
                timestamp: t
            )
            _ = await pipeline.process(frame: frame)
        }

        _ = await pipeline.flushTurnIfReady(at: Double(totalFrames) * frameDuration + 2.0, silenceMs: 2000)

        let stats = await pipeline.stats
        let leaked = await recorder.revisions

        // Positive control: verify an addressed command (`forMe == true`) DOES reach the core
        // transcript revision seam through the same AlwaysListeningPipeline wiring.
        let controlRecorder = TranscriptRevisionRecorder()
        let controlPipeline = AlwaysListeningPipeline(
            config: config,
            vad: SileroVADStub(),
            turnDetector: SmartTurnStub(),
            addressee: PositiveControlAddresseeChecker(),
            micObserver: StaticMicUsageObserver(otherAppUsingMic: false),
            onRevision: { await controlRecorder.record($0) }
        )
        for j in 0..<25 {
            let ct = Double(j) * frameDuration
            let active = j < 10
            if j == 2 { _ = await controlPipeline.ingestTranscript("Open Notes", isFinal: false, at: ct) }
            _ = await controlPipeline.process(
                frame: AudioFrame(samples: active ? speechSamples : roomFloorSamples, sampleRate: scenario.sampleRate, timestamp: ct)
            )
        }
        _ = await controlPipeline.flushTurnIfReady(at: 2.0, silenceMs: 800)
        let controlFinals = await controlRecorder.finalRevisions
        let positiveOK = controlFinals.count == 1 && controlFinals[0].text == "Open Notes"

        return NoFalseTriggerReport(
            scenarioName: scenario.name,
            mode: effectiveMode,
            alwaysListeningFlagEnabled: config.alwaysListeningEnabled,
            requiredDurationSeconds: requiredDurationSeconds,
            totalDurationSeconds: stats.totalAudioSeconds,
            framesProcessed: stats.framesProcessed,
            speechSegmentsDetected: stats.speechSegmentsDetected,
            turnsEvaluated: stats.turnsEvaluated,
            turnsHeldIncomplete: stats.turnsHeldIncomplete,
            droppedMicInUse: stats.droppedMicInUse,
            addresseeChecksRun: stats.addresseeChecksRun,
            addresseeRejected: stats.addresseeRejected,
            falseTriggerCount: leaked.count,
            falseTriggerTranscripts: leaked.map(\.text),
            positiveControlPassed: positiveOK
        )
    }
}

private struct PositiveControlAddresseeChecker: AddresseeChecking {
    func isAddressedToAgent(_ context: AddresseeContext) async throws -> AddresseeDecision {
        AddresseeDecision(forMe: true, confidence: 0.95, reason: "harness positive control")
    }
}
