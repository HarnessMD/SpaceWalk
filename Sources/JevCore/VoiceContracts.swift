import Foundation

// Phase 4 voice contracts: capture mode defaults, voice transcript metadata bridged onto the
// single existing `TranscriptRevision` core seam, the addressee ("is this for me?") hook, and
// microphone-in-use observation. Pure Swift / Foundation with no AppKit, no AVFoundation, and
// no model weights.

// MARK: - Capture mode & configuration

/// How a spoken utterance was captured. Push-to-talk is the default (OPEN-6); always-listening
/// is strictly opt-in behind `VoiceModeConfig.alwaysListeningEnabled`.
public enum VoiceCaptureMode: String, Codable, Sendable, Equatable {
    case pushToTalk = "push_to_talk"
    case alwaysListening = "always_listening"
}

/// Configuration for the voice front-end. Defaults enforce push-to-talk with always-listening
/// disabled and automatic pause whenever another app holds the microphone (`research/09` risk 6).
public struct VoiceModeConfig: Codable, Sendable, Equatable {
    /// Requested capture mode. Defaults to `.pushToTalk`.
    public var mode: VoiceCaptureMode
    /// Explicit feature flag guarding always-listening. Must be `true` for `.alwaysListening`
    /// to take effect; defaults to `false`.
    public var alwaysListeningEnabled: Bool
    /// Pause always-listening automatically while another app (Zoom, Meet, FaceTime, Teams)
    /// is actively using the microphone. Enforced deterministically in code before invoking
    /// `AddresseeChecking`. Defaults to `true`.
    public var pauseWhenMicInUse: Bool
    /// Request macOS Voice Processing I/O acoustic echo cancellation when a live microphone
    /// input is later enabled. Defaults to `true`.
    public var voiceProcessingAEC: Bool
    /// Minimum addressee confidence required in always-listening mode before forwarding a
    /// transcript revision into the core. Defaults to `0.80` (conservative against background
    /// speech, `research/09` risk 6); calibrate against real 30-minute room recordings once an
    /// addressee model is wired.
    public var addresseeThreshold: Double

    public init(
        mode: VoiceCaptureMode = .pushToTalk,
        alwaysListeningEnabled: Bool = false,
        pauseWhenMicInUse: Bool = true,
        voiceProcessingAEC: Bool = true,
        addresseeThreshold: Double = 0.8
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

// MARK: - Voice transcript bridged onto the single core TranscriptRevision seam

/// One voice transcript emitted by Phase 4 (Voice).
///
/// Invariants:
/// - `rawText` is verbatim recognizer output, frozen once emitted and NEVER normalized, so
///   Phase 3's typed-text `UTF16Span` slices safely into the user's exact words (`10-build-path.md` §4).
/// - `revision` is strictly monotonic per `utteranceId`.
/// - `asTranscriptRevision` is the sole bridge into `JevCore` (`CommandSession` /
///   `UtteranceAssembler`), which owns `Utterance` construction, virtual continuations (`<id>+1`),
///   `consumedPrefix`, and `intentEpoch` bumps (`docs/SEAMS.md`).
/// - Responsibility split for "is this for me?": in push-to-talk the hotkey decides `forMe`
///   (`addressee.forMe == true`); in always-listening `AddresseeChecking` gates before the decider.
///   When `addressee` is present, Phase 3 does not need to ask `StepDecisions.forMe` a second time.
public struct VoiceTranscript: Codable, Sendable, Equatable {
    public var utteranceId: String
    public var revision: Int
    /// Verbatim recognizer text; frozen once emitted and never normalized.
    public var rawText: String
    public var isFinal: Bool
    public var mode: VoiceCaptureMode
    public var startedAt: TimeInterval
    public var updatedAt: TimeInterval
    /// Optional pre-settled addressee verdict (always set on push-to-talk or after
    /// `AddresseeChecking` passes in always-listening) so Phase 3 avoids double-inferring `forMe`.
    public var addressee: AddresseeDecision?
    /// Optional semantic end-of-turn verdict (e.g. from Smart Turn v3.2) to pair with
    /// Phase 3's `StepDecisions.requestComplete`.
    public var turnEnd: TurnEndDecision?

    public init(
        utteranceId: String,
        revision: Int,
        rawText: String,
        isFinal: Bool,
        mode: VoiceCaptureMode,
        startedAt: TimeInterval,
        updatedAt: TimeInterval,
        addressee: AddresseeDecision? = nil,
        turnEnd: TurnEndDecision? = nil
    ) {
        self.utteranceId = utteranceId
        self.revision = revision
        self.rawText = rawText
        self.isFinal = isFinal
        self.mode = mode
        self.startedAt = startedAt
        self.updatedAt = updatedAt
        self.addressee = addressee
        self.turnEnd = turnEnd
    }

    enum CodingKeys: String, CodingKey {
        case utteranceId, revision, rawText, isFinal, mode, startedAt, updatedAt, addressee, turnEnd
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        utteranceId = try c.decode(String.self, forKey: .utteranceId)
        revision = try c.decode(Int.self, forKey: .revision)
        rawText = try c.decode(String.self, forKey: .rawText)
        isFinal = try c.decode(Bool.self, forKey: .isFinal)
        mode = try c.decode(VoiceCaptureMode.self, forKey: .mode)
        startedAt = try c.decode(TimeInterval.self, forKey: .startedAt)
        updatedAt = try c.decode(TimeInterval.self, forKey: .updatedAt)
        addressee = try c.decodeIfPresent(AddresseeDecision.self, forKey: .addressee)
        turnEnd = try c.decodeIfPresent(TurnEndDecision.self, forKey: .turnEnd)
    }

    /// Sole bridge into the core transcript seam (`CommandSession.handleTranscript(_:)`).
    public var asTranscriptRevision: TranscriptRevision {
        TranscriptRevision(utteranceId: utteranceId, text: rawText, isFinal: isFinal, at: updatedAt)
    }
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
/// Responsibility split with Phase 3 `StepDecisions.forMe`:
/// - In push-to-talk mode, holding the hotkey decides `forMe` (`true`).
/// - In always-listening mode, `AddresseeChecking` gates before the decider so rejected
///   background speech never enters `DecisionBatch` and Phase 3 does not ask `forMe` twice.
/// - Phase 4 leaves this strictly as a protocol with no model attached.
public protocol AddresseeChecking: Sendable {
    func isAddressedToAgent(_ context: AddresseeContext) async throws -> AddresseeDecision
}

/// Default fail-closed addressee checker used when no Phase 3 model is wired yet.
///
/// In push-to-talk mode the user explicitly held the hotkey, so `forMe` is `true`.
/// In always-listening mode it fails closed (`forMe = false`) — and also explicitly rejects
/// whenever another app holds the microphone — so background speech can never trigger actions
/// before an addressee model is configured.
public struct PushToTalkOnlyAddresseeChecker: AddresseeChecking, Sendable {
    public init() {}

    public func isAddressedToAgent(_ context: AddresseeContext) async throws -> AddresseeDecision {
        if context.mode == .pushToTalk {
            return AddresseeDecision(forMe: true, confidence: 1.0, reason: "push-to-talk key held")
        }
        if context.otherAppUsingMic {
            return AddresseeDecision(forMe: false, confidence: 1.0, reason: "another app is using the microphone")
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
