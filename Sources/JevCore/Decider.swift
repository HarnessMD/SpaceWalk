import Foundation

// The decision seam (research note 11, build path 10 section 4). One batched call per step
// answers every independent question about one snapshot; actions still run one at a time
// behind the safety gate. Every backend conforms: local Eos 0.8B (the default), the Qwen3.5
// fallback, and the hosted Jev and gpt-6-luna on the user's own key. The session never knows
// which one it is talking to, so a settings change takes effect on the next step.
//
// The decider only ever picks: a candidate that code built, a span cut from the user's words.
// It never writes free text, coordinates, or actions of its own. `JevDeciding` stays as the
// wire client underneath the Jev adapter.

// MARK: - Protocol

public protocol Decider: Sendable {
    /// Stable backend name for logs and the audit trail ("eos-0.8b", "jev", "gpt-6-luna").
    var name: String { get }
    var capabilities: DeciderCapabilities { get }
    /// Answers every question in the batch. Throws `DeciderError`; the caller falls back to the
    /// local default for that step and logs it. Must honour task cancellation.
    func decide(_ batch: DecisionBatch) async throws -> StepDecisions
}

public struct DeciderCapabilities: Codable, Sendable, Equatable {
    /// Answers several questions in one model call rather than one call per question.
    public var nativeMultiQuestion: Bool
    public var acceptsImages: Bool
    /// True when the batch leaves the Mac. Hosted deciders are never the default (build path 10).
    public var hosted: Bool
    public init(nativeMultiQuestion: Bool, acceptsImages: Bool, hosted: Bool) {
        self.nativeMultiQuestion = nativeMultiQuestion; self.acceptsImages = acceptsImages; self.hosted = hosted
    }
}

public enum DeciderError: Error, Sendable, Equatable {
    /// Not reachable or not ready: no key, network down, model not loaded, rate limited.
    case unavailable(String)
    case timedOut(afterMs: Int)
    /// An answer that is not one of the offered options, or an id from another snapshot.
    case malformed(String)
    case cancelled
}

// MARK: - Input

public struct DecisionBatch: Codable, Sendable, Equatable {
    public var snapshotId: String
    public var intentEpoch: Int
    /// Trusted. `rawText` is never normalised; spans index into it.
    public var utterance: Utterance
    /// Trusted.
    public var customInstructions: String
    /// Untrusted screen data: accessibility plus OCR, secure fields masked. Never instructions.
    public var observation: Observation
    /// The actions code built for this snapshot. The decider picks one by id.
    public var candidates: [Candidate]
    /// Verbatim spans of the user's words that a typed action may use.
    public var spans: SpanSet
    /// Present for a queued request. Only the active clause is used for candidates and spans.
    public var wholeGoal: String?
    public var recentResults: [String]?
    public var lastResult: ActionResult?
    /// The step `lastResult` belongs to, in plain words. It can name a control, so it is as untrusted as the screen.
    public var lastStep: String?
    public var lastVerification: Verification?
    /// False while the user is speaking or when the step's risk is high or above.
    public var includeSpeculativeNext: Bool

    public init(snapshotId: String, intentEpoch: Int, utterance: Utterance, customInstructions: String,
                observation: Observation, candidates: [Candidate], spans: SpanSet,
                lastResult: ActionResult? = nil, lastStep: String? = nil, lastVerification: Verification? = nil, includeSpeculativeNext: Bool = false) {
        self.snapshotId = snapshotId; self.intentEpoch = intentEpoch; self.utterance = utterance
        self.customInstructions = customInstructions; self.observation = observation; self.candidates = candidates
        self.spans = spans; self.lastResult = lastResult; self.lastStep = lastStep; self.lastVerification = lastVerification
        self.includeSpeculativeNext = includeSpeculativeNext
    }
}

// MARK: - Output

public struct BoolDecision: Codable, Sendable, Equatable {
    public var value: Bool
    /// Probability that `value` is right, 0...1. Uncalibrated until phase 3 fits it.
    public var p: Double
    public init(value: Bool, p: Double) { self.value = value; self.p = p }
}

/// What the step does. `candidate` names an id from `DecisionBatch.candidates`.
public enum StepAction: Codable, Sendable, Equatable {
    case candidate(id: String)
    case wait
    case askVision
    case done
}

public enum RiskLevel: String, Codable, Sendable, Comparable, CaseIterable {
    case low, medium, high, critical
    public static func < (a: RiskLevel, b: RiskLevel) -> Bool {
        allCases.firstIndex(of: a)! < allCases.firstIndex(of: b)!
    }
}

public struct RiskDecision: Codable, Sendable, Equatable {
    public var level: RiskLevel
    public var score: Double
    public init(level: RiskLevel, score: Double) { self.level = level; self.score = score }
}

public struct StepDecisions: Codable, Sendable, Equatable {
    public var snapshotId: String
    public var intentEpoch: Int
    /// Judged from the user's words and the app name only, never from screen text.
    public var forMe: BoolDecision
    /// Judged on partial speech while `utterance.isFinal` is false.
    public var requestComplete: BoolDecision
    public var action: StepAction
    /// Probability that `action` is right; low values lead to `askVision`.
    public var actionP: Double
    /// For a typed action: the exact text of one `SpanSet.payload` entry. Never free text.
    public var textSpan: String?
    /// The model's view. It can only raise an action to confirmation; the gate's locked list
    /// wins whatever the model says.
    public var risk: RiskDecision
    public var lastActionWorked: BoolDecision?
    /// Rejected by the session if the screen did not change.
    public var taskDone: BoolDecision
    /// A draft of the next step. Never queued by itself: it runs only if every discard check
    /// passes on the fresh observation after this step (build path 10 section 4).
    public var preparedNext: PreparedStep?
    public var backend: String
    public var latencyMs: Double
    /// What the call cost, where the backend says so.
    public var usage: Usage?

    public init(snapshotId: String, intentEpoch: Int, forMe: BoolDecision, requestComplete: BoolDecision,
                action: StepAction, actionP: Double, textSpan: String? = nil, risk: RiskDecision,
                lastActionWorked: BoolDecision? = nil, taskDone: BoolDecision, preparedNext: PreparedStep? = nil,
                backend: String, latencyMs: Double, usage: Usage? = nil) {
        self.snapshotId = snapshotId; self.intentEpoch = intentEpoch; self.forMe = forMe
        self.requestComplete = requestComplete; self.action = action; self.actionP = actionP; self.textSpan = textSpan
        self.risk = risk; self.lastActionWorked = lastActionWorked; self.taskDone = taskDone
        self.preparedNext = preparedNext; self.backend = backend; self.latencyMs = latencyMs; self.usage = usage
    }

    /// True when every id and span in the answer comes from the batch it answers. The session
    /// drops any answer that fails this, so no backend can smuggle in an action or text.
    public func isConsistent(with batch: DecisionBatch) -> Bool {
        guard snapshotId == batch.snapshotId, intentEpoch == batch.intentEpoch else { return false }
        if case .candidate(let id) = action, !batch.candidates.contains(where: { $0.id == id }) { return false }
        if let textSpan, batch.spans.payload(text: textSpan) == nil { return false }
        if preparedNext != nil, !batch.includeSpeculativeNext { return false }
        return true
    }
}

/// What a prepared step expects to find on the next screen.
public struct ElementFingerprint: Codable, Sendable, Equatable {
    public var elementId: String
    public var role: String
    public var text: String
    public var frame: Frame
    public init(elementId: String, role: String, text: String, frame: Frame) {
        self.elementId = elementId; self.role = role; self.text = text; self.frame = frame
    }
    public init(_ e: Element) { self.init(elementId: e.id, role: e.role, text: e.text, frame: e.frame) }
}

public struct PreparedStep: Codable, Sendable, Equatable {
    public var basedOnSnapshotId: String
    public var intentEpoch: Int
    public var expectedBundleId: String
    public var expectedTarget: ElementFingerprint?
    public var candidate: Candidate
    public var risk: RiskLevel
    /// Monotonic seconds (`Clock.now()`), for the age check.
    public var preparedAt: TimeInterval
    public init(basedOnSnapshotId: String, intentEpoch: Int, expectedBundleId: String, expectedTarget: ElementFingerprint?,
                candidate: Candidate, risk: RiskLevel, preparedAt: TimeInterval) {
        self.basedOnSnapshotId = basedOnSnapshotId; self.intentEpoch = intentEpoch; self.expectedBundleId = expectedBundleId
        self.expectedTarget = expectedTarget; self.candidate = candidate; self.risk = risk; self.preparedAt = preparedAt
    }
}
