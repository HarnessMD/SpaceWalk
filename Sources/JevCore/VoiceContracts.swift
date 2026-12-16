import Foundation

// Phase 4 voice contracts: capture mode defaults, minimal transcript handoff to Phase 3's
// typed loop, the addressee ("is this for me?") hook, and microphone-in-use observation.
// Pure Swift / Foundation with no AppKit, no AVFoundation, and no model weights.

// MARK: - Capture mode & configuration

/// How a spoken utterance was captured. Push-to-talk is the default (OPEN-6); always-listening
/// is strictly opt-in behind `VoiceModeConfig.alwaysListeningEnabled`.
public enum VoiceCaptureMode: String, Codable, Sendable, Equatable {
    case pushToTalk = "push_to_talk"
    case alwaysListening = "always_listening"
}

/// Configuration for the voice front-end. Defaults enforce push-to-talk with always-listening
/// disabled and automatic pause whenever another app holds the microphone (research/09 risk 6).
public struct VoiceModeConfig: Codable, Sendable, Equatable {
    /// Requested capture mode. Defaults to `.pushToTalk`.
    public var mode: VoiceCaptureMode
    /// Explicit feature flag guarding always-listening. Must be `true` for `.alwaysListening`
    /// to take effect; defaults to `false`.
    public var alwaysListeningEnabled: Bool
    /// Pause always-listening automatically while another app (Zoom, Meet, FaceTime, Teams)
    /// is actively using the microphone. Defaults to `true`.
    public var pauseWhenMicInUse: Bool
    /// Request macOS Voice Processing I/O acoustic echo cancellation when a live microphone
    /// input is later enabled. Defaults to `true`.
    public var voiceProcessingAEC: Bool
    /// Minimum addressee confidence required in always-listening mode before forwarding a
    /// transcript to the typed loop.
    public var addresseeThreshold: Double

    public init(
        mode: VoiceCaptureMode = .pushToTalk,
        alwaysListeningEnabled: Bool = false,
        pauseWhenMicInUse: Bool = true,
        voiceProcessingAEC: Bool = true,
        addresseeThreshold: Double = 0.5
    ) {
        self.mode = mode
        self.alwaysListeningEnabled = alwaysListeningEnabled
        self.pauseWhenMicInUse = pauseWhenMicInUse
        self.voiceProcessingAEC = voiceProcessingAEC
        self.addresseeThreshold = min(max(addresseeThreshold, 0.0), 1.0)
    }

    /// Defense-in-depth mode resolution: `.alwaysListening` is active only when both requested
    /// and explicitly enabled by `alwaysListeningEnabled`.
    public var effectiveMode: VoiceCaptureMode {
        (mode == .alwaysListening && alwaysListeningEnabled) ? .alwaysListening : .pushToTalk
    }
}

// MARK: - Minimal Phase 4 -> Phase 3 transcript handoff

/// One voice transcript handed from Phase 4 (Voice) to Phase 3 (Typed Loop).
///
/// `rawText` is verbatim recognizer output and is NEVER normalized, preserving the Phase 3
/// safety invariant that typed text is always a slice of what the user said (`10-build-path.md` §4).
public struct VoiceTranscript: Codable, Sendable, Equatable {
    public var utteranceId: String
    public var revision: Int
    /// Verbatim recognizer text; never normalized.
    public var rawText: String
    public var isFinal: Bool
    public var mode: VoiceCaptureMode
    public var startedAt: TimeInterval
    public var updatedAt: TimeInterval

    public init(
        utteranceId: String,
        revision: Int,
        rawText: String,
        isFinal: Bool,
        mode: VoiceCaptureMode,
        startedAt: TimeInterval,
        updatedAt: TimeInterval
    ) {
        self.utteranceId = utteranceId
        self.revision = revision
        self.rawText = rawText
        self.isFinal = isFinal
        self.mode = mode
        self.startedAt = startedAt
        self.updatedAt = updatedAt
    }

    /// Direct bridge to `JevCore.Utterance` (used by Phase 3 `DecisionBatch`).
    public func toUtterance(consumedPrefix: String = "", intentEpoch: Int = 0) -> Utterance {
        Utterance(
            id: utteranceId,
            physicalId: utteranceId,
            revision: revision,
            rawText: rawText,
            isFinal: isFinal,
            startedAt: startedAt,
            updatedAt: updatedAt,
            consumedPrefix: consumedPrefix,
            intentEpoch: intentEpoch
        )
    }

    /// Direct bridge to the existing `TranscriptRevision` accepted by `CommandSession`.
    public var asTranscriptRevision: TranscriptRevision {
        TranscriptRevision(utteranceId: utteranceId, text: rawText, isFinal: isFinal, at: updatedAt)
    }
}

/// Minimal handoff protocol from Phase 4 (Voice) into Phase 3 (Typed Loop).
public protocol VoiceTranscriptSink: Sendable {
    func receive(_ transcript: VoiceTranscript) async
    func endUtterance(id: String, reason: String) async
}

// MARK: - Addressee ("is this for me?") hook

/// Input to the "is this for me?" addressee check.
///
/// Security invariant (`10-build-path.md` §4, `11-parallel-decider.md` §4): contains ONLY
/// trusted voice text and local app/call metadata. Untrusted screen or web-page text MUST
/// NEVER be added here, so prompt injection on screen cannot spoof `forMe`.
public struct AddresseeContext: Codable, Sendable, Equatable {
    public var transcript: String
    public var isFinal: Bool
    public var mode: VoiceCaptureMode
    public var frontmostAppName: String?
    public var frontmostAppBundleId: String?
    public var recentAgentTurnSecondsAgo: TimeInterval?
    public var otherAppUsingMic: Bool

    public init(
        transcript: String,
        isFinal: Bool,
        mode: VoiceCaptureMode,
        frontmostAppName: String? = nil,
        frontmostAppBundleId: String? = nil,
        recentAgentTurnSecondsAgo: TimeInterval? = nil,
        otherAppUsingMic: Bool = false
    ) {
        self.transcript = transcript
        self.isFinal = isFinal
        self.mode = mode
        self.frontmostAppName = frontmostAppName
        self.frontmostAppBundleId = frontmostAppBundleId
        self.recentAgentTurnSecondsAgo = recentAgentTurnSecondsAgo
        self.otherAppUsingMic = otherAppUsingMic
    }
}

/// Result of the "is this for me?" check.
public struct AddresseeDecision: Codable, Sendable, Equatable {
    public var forMe: Bool
    public var confidence: Double
    public var reason: String

    public init(forMe: Bool, confidence: Double, reason: String) {
        self.forMe = forMe
        self.confidence = min(max(confidence, 0.0), 1.0)
        self.reason = reason
    }
}

/// Protocol hook for the "is this for me?" check.
///
/// Phase 4 leaves this strictly as a protocol with no model attached. Phase 3 wires the
/// resident decider (`StepDecisions.forMe`) or an optional lightweight classifier behind it.
public protocol AddresseeChecking: Sendable {
    func isAddressedToAgent(_ context: AddresseeContext) async throws -> AddresseeDecision
}

/// Default fail-closed addressee checker used when no Phase 3 model is wired yet.
///
/// In push-to-talk mode the user explicitly held the hotkey, so `forMe` is `true`.
/// In always-listening mode it fails closed (`forMe = false`) so background speech can never
/// trigger actions before an addressee model is explicitly configured.
public struct PushToTalkOnlyAddresseeChecker: AddresseeChecking, Sendable {
    public init() {}

    public func isAddressedToAgent(_ context: AddresseeContext) async throws -> AddresseeDecision {
        if context.mode == .pushToTalk {
            return AddresseeDecision(forMe: true, confidence: 1.0, reason: "push-to-talk key held")
        }
        return AddresseeDecision(forMe: false, confidence: 1.0, reason: "no always-listening addressee model configured (fail-closed)")
    }
}

// MARK: - Microphone call-awareness guard

/// Reports whether another app (for example Zoom, Meet, FaceTime, or Teams) currently holds
/// the microphone, so always-listening can pause automatically (`research/09` risk 6).
public protocol MicUsageObserving: Sendable {
    func isAnotherAppUsingMicrophone() async -> Bool
}

/// Deterministic `MicUsageObserving` implementation for fixture tests and harnesses.
public actor StaticMicUsageObserver: MicUsageObserving {
    private var inUse: Bool

    public init(otherAppUsingMic: Bool = false) {
        self.inUse = otherAppUsingMic
    }

    public func setOtherAppUsingMic(_ inUse: Bool) {
        self.inUse = inUse
    }

    public func isAnotherAppUsingMicrophone() async -> Bool {
        inUse
    }
}
