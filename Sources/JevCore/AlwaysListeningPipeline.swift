import Foundation

/// Counters emitted by `AlwaysListeningPipeline` for observability and the 30-minute
/// no-false-trigger test harness.
public struct AlwaysListeningStats: Codable, Sendable, Equatable {
    public var framesProcessed: Int = 0
    public var totalAudioSeconds: Double = 0
    public var speechSegmentsDetected: Int = 0
    public var turnsEvaluated: Int = 0
    public var turnsHeldIncomplete: Int = 0
    public var turnsCompleted: Int = 0
    public var droppedFlagDisabled: Int = 0
    public var droppedMicInUse: Int = 0
    public var addresseeChecksRun: Int = 0
    public var addresseeRejected: Int = 0
    public var addresseeErrors: Int = 0
    public var transcriptsForwarded: Int = 0

    public init() {}
}

/// Optional always-listening pipeline built on `VoiceActivityDetecting` (Silero VAD protocol),
/// `TurnEndingDetecting` (Smart Turn protocol), `AddresseeChecking` ("is this for me?" hook),
/// and `MicUsageObserving` (call-awareness guard).
///
/// Strictly gated behind `VoiceModeConfig.alwaysListeningEnabled` (default `false`). When the
/// flag is off, or when another app holds the microphone and `pauseWhenMicInUse` is true, the
/// pipeline drops input deterministically before invoking `AddresseeChecking` and emits zero
/// transcript revisions. Accepted turns bridge onto the single core `TranscriptRevision` seam
/// (`asTranscriptRevision`) with `addressee` and `turnEnd` attached so Phase 3 avoids
/// double-inferring `forMe`.
public actor AlwaysListeningPipeline {
    public nonisolated let config: VoiceModeConfig
    private let vad: any VoiceActivityDetecting
    private let turnDetector: any TurnEndingDetecting
    private let addressee: any AddresseeChecking
    private let micObserver: any MicUsageObserving
    private let onRevision: PushToTalkPipeline.RevisionHandler
    private let onEndUtterance: PushToTalkPipeline.UtteranceEndHandler
    private let turnEvalCadenceMs: Double
    /// Bounded PCM tail kept for audio-native end-of-turn models (Smart Turn v3.2 uses up to 8 s).
    private let maxTurnAudioSamples: Int

    public private(set) var stats = AlwaysListeningStats()
    public private(set) var pausedForCall = false

    private var inSpeech = false
    private var speechStartAt: TimeInterval?
    private var speechEndAt: TimeInterval?
    private var lastTurnEvalAt: TimeInterval?
    private var speechFramesInTurn = 0
    private var turnAudioSamples: [Float] = []
    private var pendingText = ""
    private var utteranceSeq = 0
    private var trackedSampleRate = 0
    private var trackedSampleCount: Int64 = 0
    private var priorRateSeconds: Double = 0

    // Trusted local metadata only — NEVER untrusted screen/page text (10-build-path.md §4).
    private var frontmostAppName: String?
    private var frontmostAppBundleId: String?
    private var lastAgentTurnAt: TimeInterval?

    public init(
        config: VoiceModeConfig,
        vad: any VoiceActivityDetecting = SileroVADStub(),
        turnDetector: any TurnEndingDetecting = SmartTurnStub(),
        addressee: any AddresseeChecking = PushToTalkOnlyAddresseeChecker(),
        micObserver: any MicUsageObserving = StaticMicUsageObserver(otherAppUsingMic: false),
        turnEvalCadenceMs: Double = 150,
        maxTurnAudioSamples: Int = AudioFrame.defaultSampleRate * 8,
        onRevision: @escaping PushToTalkPipeline.RevisionHandler = { _ in },
        onEndUtterance: @escaping PushToTalkPipeline.UtteranceEndHandler = { _, _ in }
    ) {
        self.config = config
        self.vad = vad
        self.turnDetector = turnDetector
        self.addressee = addressee
        self.micObserver = micObserver
        self.turnEvalCadenceMs = max(0, turnEvalCadenceMs)
        self.maxTurnAudioSamples = max(0, maxTurnAudioSamples)
        self.onRevision = onRevision
        self.onEndUtterance = onEndUtterance
    }

    public var isEnabled: Bool {
        config.effectiveMode == .alwaysListening
    }

    /// Updates trusted local context for `AddresseeChecking` (never screen/page text).
    public func setContext(
        frontmostAppName: String?,
        frontmostAppBundleId: String? = nil,
        lastAgentTurnAt: TimeInterval? = nil
    ) {
        self.frontmostAppName = frontmostAppName
        self.frontmostAppBundleId = frontmostAppBundleId
        self.lastAgentTurnAt = lastAgentTurnAt
    }

    /// Feeds one PCM `AudioFrame` through the feature flag, call-awareness guard, Silero VAD
    /// protocol, and (on silence gaps) the Smart Turn + Addressee protocols.
    @discardableResult
    public func process(frame: AudioFrame) async -> VADDecision? {
        stats.framesProcessed += 1
        if frame.sampleRate > 0 {
            if trackedSampleRate == 0 {
                trackedSampleRate = frame.sampleRate
            } else if trackedSampleRate != frame.sampleRate {
                priorRateSeconds += Double(trackedSampleCount) / Double(trackedSampleRate)
                trackedSampleRate = frame.sampleRate
                trackedSampleCount = 0
            }
            trackedSampleCount += Int64(frame.samples.count)
            stats.totalAudioSeconds = priorRateSeconds + Double(trackedSampleCount) / Double(trackedSampleRate)
        }

        guard isEnabled else {
            stats.droppedFlagDisabled += 1
            await resetTurnState()
            return nil
        }

        if config.pauseWhenMicInUse, await micObserver.isAnotherAppUsingMicrophone() {
            pausedForCall = true
            stats.droppedMicInUse += 1
            await resetTurnState()
            return nil
        }
        pausedForCall = false

        let decision = await vad.process(frame: frame)
        if decision.isSpeech {
            if !inSpeech {
                inSpeech = true
                if speechStartAt == nil { speechStartAt = frame.timestamp }
                speechEndAt = nil
                lastTurnEvalAt = nil
                stats.speechSegmentsDetected += 1
            }
            speechFramesInTurn += 1
            appendBoundedAudio(frame.samples)
            return decision
        }

        if inSpeech {
            inSpeech = false
            speechEndAt = frame.timestamp
            lastTurnEvalAt = nil
        }

        if let endAt = speechEndAt, !pendingText.isEmpty {
            let shouldEval = lastTurnEvalAt.map { (frame.timestamp - $0) * 1000 >= turnEvalCadenceMs } ?? true
            if shouldEval {
                lastTurnEvalAt = frame.timestamp
                let silenceMs = max(0, (frame.timestamp - endAt) * 1000)
                _ = await evaluateAndDispatchIfComplete(now: frame.timestamp, silenceMs: silenceMs)
            }
        }
        return decision
    }

    /// Records the latest recognizer transcript associated with the active speech turn.
    @discardableResult
    public func ingestTranscript(_ rawText: String, isFinal: Bool, at now: TimeInterval) async -> Bool {
        guard isEnabled else {
            stats.droppedFlagDisabled += 1
            return false
        }
        if config.pauseWhenMicInUse, await micObserver.isAnotherAppUsingMicrophone() {
            pausedForCall = true
            stats.droppedMicInUse += 1
            await resetTurnState()
            return false
        }
        pausedForCall = false

        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        pendingText = trimmed
        if speechStartAt == nil { speechStartAt = now }

        if isFinal, !inSpeech {
            let silenceMs = speechEndAt.map { max(0, (now - $0) * 1000) } ?? 0
            _ = await evaluateAndDispatchIfComplete(now: now, silenceMs: silenceMs)
        }
        return true
    }

    /// Explicitly evaluates end-of-turn + addressee for any pending text (e.g. at end of stream
    /// or after a known silence gap).
    @discardableResult
    public func flushTurnIfReady(at now: TimeInterval, silenceMs: Double? = nil) async -> VoiceTranscript? {
        guard isEnabled else {
            stats.droppedFlagDisabled += 1
            await resetTurnState()
            return nil
        }
        if config.pauseWhenMicInUse, await micObserver.isAnotherAppUsingMicrophone() {
            pausedForCall = true
            stats.droppedMicInUse += 1
            await resetTurnState()
            return nil
        }
        guard !pendingText.isEmpty else { return nil }
        let gap = silenceMs ?? speechEndAt.map { max(0, (now - $0) * 1000) } ?? 0
        return await evaluateAndDispatchIfComplete(now: now, silenceMs: gap)
    }

    public func reset() async {
        pausedForCall = false
        await vad.reset()
        await resetTurnState()
    }

    // MARK: Internal

    private func appendBoundedAudio(_ samples: [Float]) {
        guard maxTurnAudioSamples > 0, !samples.isEmpty else { return }
        turnAudioSamples.append(contentsOf: samples)
        let overflow = turnAudioSamples.count - maxTurnAudioSamples
        if overflow > 0 {
            turnAudioSamples.removeFirst(overflow)
        }
    }

    private func evaluateAndDispatchIfComplete(now: TimeInterval, silenceMs: Double) async -> VoiceTranscript? {
        let text = pendingText
        guard !text.isEmpty else { return nil }
        let start = speechStartAt ?? now
        let speechDurationMs = max(0, ((speechEndAt ?? now) - start) * 1000)

        let turnDecision = await turnDetector.evaluate(
            TurnEndInput(
                transcript: text,
                silenceMs: silenceMs,
                speechDurationMs: speechDurationMs,
                audioFramesCount: speechFramesInTurn,
                audioSamples: turnAudioSamples
            )
        )
        stats.turnsEvaluated += 1
        guard turnDecision.isComplete else {
            stats.turnsHeldIncomplete += 1
            return nil
        }
        stats.turnsCompleted += 1

        // Gate on the "is this for me?" addressee hook using trusted metadata ONLY.
        let recentTurnAge = lastAgentTurnAt.map { max(0, now - $0) }
        let context = AddresseeContext(
            transcript: text,
            isFinal: true,
            mode: .alwaysListening,
            frontmostAppName: frontmostAppName,
            frontmostAppBundleId: frontmostAppBundleId,
            recentAgentTurnSecondsAgo: recentTurnAge,
            otherAppUsingMic: false
        )

        let addresseeDecision: AddresseeDecision
        do {
            addresseeDecision = try await addressee.isAddressedToAgent(context)
            stats.addresseeChecksRun += 1
        } catch {
            // Fail closed if the addressee hook errors.
            stats.addresseeErrors += 1
            stats.addresseeRejected += 1
            await resetTurnState()
            return nil
        }

        guard addresseeDecision.forMe, addresseeDecision.confidence >= config.addresseeThreshold else {
            stats.addresseeRejected += 1
            await resetTurnState()
            return nil
        }

        let uid = "al\(utteranceSeq)"
        utteranceSeq += 1
        let vt = VoiceTranscript(
            utteranceId: uid,
            revision: 1,
            rawText: text,
            isFinal: true,
            mode: .alwaysListening,
            startedAt: start,
            updatedAt: now,
            addressee: addresseeDecision,
            turnEnd: turnDecision
        )
        await onRevision(vt.asTranscriptRevision)
        await onEndUtterance(uid, "always_listening_turn_complete")
        stats.transcriptsForwarded += 1
        await resetTurnState()
        return vt
    }

    private func resetTurnState() async {
        inSpeech = false
        speechStartAt = nil
        speechEndAt = nil
        lastTurnEvalAt = nil
        speechFramesInTurn = 0
        turnAudioSamples.removeAll(keepingCapacity: false)
        pendingText = ""
        await turnDetector.reset()
    }
}
