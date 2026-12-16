import Foundation

// Shared speculative PreparedStep 5-check discard rule (`research/11-parallel-decider.md` §3).
// Backend-agnostic pure function in `JevCore` so every Decider backend (local Eos, local Qwen3.5,
// hosted Jev, hosted gpt-6-luna) applies the exact same pre-gate validity checks.

public enum PreparedStepDiscardReason: String, Codable, Sendable, Equatable {
    case intentEpochChanged
    case userTookOver
    case appFocusChanged
    case priorActionFailed
    case targetMissing
    case targetNowSecure
    case targetMetadataChanged
    case targetMovedTooFar
    case targetResizedTooMuch
    case expired
    case riskTooHigh
}

public enum PreparedStepCheckResult: Sendable, Equatable {
    case valid
    case discard(PreparedStepDiscardReason)
}

public extension PreparedStep {
    typealias Discard = PreparedStepDiscardReason

    /// Evaluates all 5 mandatory post-action discard checks from `research/11-parallel-decider.md` §3
    /// against a fresh `Observation` before a speculative `PreparedStep` may enter `SafetyGate`.
    /// Returns `nil` when the prepared step is still valid, or the first failing `Discard` reason.
    func check(
        fresh: Observation,
        currentIntentEpoch: Int,
        userTookOver: Bool,
        priorActionWorkedP: Double,
        priorVerification: Verification? = nil,
        now: TimeInterval,
        minPriorWorkedP: Double = 0.75,
        maxCenterDriftPt: Double = 12.0,
        maxSizeDeltaRatio: Double = 0.20,
        maxAgeSeconds: TimeInterval = 0.75
    ) -> Discard? {
        // 1. Epoch / takeover invalidation
        if userTookOver { return .userTookOver }
        if intentEpoch != currentIntentEpoch { return .intentEpochChanged }

        // 2. Frontmost app focus match
        if fresh.app.bundleId != expectedBundleId {
            return .appFocusChanged
        }

        // 3. Prior action outcome
        if priorActionWorkedP < minPriorWorkedP { return .priorActionFailed }
        if let ver = priorVerification, ver.outcome == .failed { return .priorActionFailed }

        // 4. Target element fingerprint & geometry drift
        if let expected = expectedTarget {
            guard let matched = fresh.elements.first(where: { $0.id == expected.elementId }) else {
                return .targetMissing
            }
            if matched.secure { return .targetNowSecure }
            if matched.role != expected.role || matched.text != expected.text {
                return .targetMetadataChanged
            }
            let dx = matched.frame.center.x - expected.frame.center.x
            let dy = matched.frame.center.y - expected.frame.center.y
            let drift = (dx * dx + dy * dy).squareRoot()
            if drift > maxCenterDriftPt { return .targetMovedTooFar }

            let widthRatio = expected.frame.width > 0
                ? abs(matched.frame.width - expected.frame.width) / expected.frame.width : 0
            let heightRatio = expected.frame.height > 0
                ? abs(matched.frame.height - expected.frame.height) / expected.frame.height : 0
            if max(widthRatio, heightRatio) > maxSizeDeltaRatio {
                return .targetResizedTooMuch
            }
        }

        // 5. Age & risk ceiling
        if (now - preparedAt) > maxAgeSeconds { return .expired }
        if risk >= .high { return .riskTooHigh }

        return nil
    }
}

public enum PreparedStepValidator {
    /// Convenience wrapper over `PreparedStep.check(fresh:...)` returning `PreparedStepCheckResult`.
    public static func validate(
        _ prepared: PreparedStep,
        freshObservation: Observation,
        currentIntentEpoch: Int,
        userTookOver: Bool,
        priorActionWorkedP: Double,
        priorVerification: Verification? = nil,
        now: TimeInterval,
        minPriorWorkedP: Double = 0.75,
        maxCenterDriftPt: Double = 12.0,
        maxSizeDeltaRatio: Double = 0.20,
        maxAgeSeconds: TimeInterval = 0.75
    ) -> PreparedStepCheckResult {
        if let reason = prepared.check(
            fresh: freshObservation,
            currentIntentEpoch: currentIntentEpoch,
            userTookOver: userTookOver,
            priorActionWorkedP: priorActionWorkedP,
            priorVerification: priorVerification,
            now: now,
            minPriorWorkedP: minPriorWorkedP,
            maxCenterDriftPt: maxCenterDriftPt,
            maxSizeDeltaRatio: maxSizeDeltaRatio,
            maxAgeSeconds: maxAgeSeconds
        ) {
            return .discard(reason)
        }
        return .valid
    }
}
