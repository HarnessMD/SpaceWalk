import Foundation

// Phase 3 local default decider: FluidUse Decision 2.0 Eos 0.8B adapter conforming to `Decider`
// (`Sources/JevCore/Decider.swift`, `docs/SEAMS.md`, `research/11-parallel-decider.md`).
//
// Pure Swift / Foundation with no CoreML or AppKit imports so every rule, prompt boundary,
// calibration check, and speculative-discard check runs deterministically in CI without weights.
// The live Core ML `Decision2Manager` implementation sits in `JevMac/FluidUseEosBackend.swift`.

// MARK: - Backend abstraction (mirrors FluidUse Decision2Manager.answer)

public struct Decision2ChoiceOption: Codable, Sendable, Equatable {
    public var key: String
    public var description: String
    public init(key: String, description: String) {
        self.key = key
        self.description = description
    }
}

public enum Decision2QuestionSpec: Codable, Sendable, Equatable {
    case choice(instructions: String, options: [Decision2ChoiceOption])
    case noul(instructions: String, noLabel: String = "No", yesLabel: String = "Yes")
    case score(instructions: String, levels: [String])
}

public struct Decision2BatchQuestion: Codable, Sendable, Equatable {
    public var id: String
    public var spec: Decision2QuestionSpec
    public init(id: String, spec: Decision2QuestionSpec) {
        self.id = id
        self.spec = spec
    }
}

public struct Decision2BatchAnswer: Codable, Sendable, Equatable {
    public var id: String
    /// Selected option key for `choice`, `"true"` / `"false"` for `noul`, or `"0"`..`"N-1"` for `score`.
    public var selectedKey: String
    /// Ordered probabilities matching the question's options (sum ~ 1.0).
    public var probabilities: [Double]
    /// Ordered option keys matching `probabilities`.
    public var optionKeys: [String]
    /// Expected weighted score (for `score` questions) or `yes` probability (for `noul`).
    public var expectedScore: Double?

    public init(
        id: String,
        selectedKey: String,
        probabilities: [Double],
        optionKeys: [String],
        expectedScore: Double? = nil
    ) {
        self.id = id
        self.selectedKey = selectedKey
        self.probabilities = probabilities
        self.optionKeys = optionKeys
        self.expectedScore = expectedScore
    }

    public var topProbability: Double {
        probabilities.max() ?? 0.0
    }

    public var yesProbability: Double {
        if let idx = optionKeys.firstIndex(of: "true"), idx < probabilities.count {
            return probabilities[idx]
        }
        return selectedKey == "true" ? topProbability : (1.0 - topProbability)
    }

    public func probability(for key: String) -> Double {
        guard let idx = optionKeys.firstIndex(of: key), idx < probabilities.count else { return 0.0 }
        return probabilities[idx]
    }
}

public struct Decision2BatchResult: Codable, Sendable, Equatable {
    public var answers: [Decision2BatchAnswer]
    public var inputTokens: Int
    public var calls: Int
    public var latencyMs: Double

    public init(answers: [Decision2BatchAnswer], inputTokens: Int = 0, calls: Int = 1, latencyMs: Double = 0) {
        self.answers = answers
        self.inputTokens = inputTokens
        self.calls = calls
        self.latencyMs = latencyMs
    }

    public subscript(id: String) -> Decision2BatchAnswer? {
        answers.first { $0.id == id }
    }
}

/// Thin runtime boundary for Decision 2.0 (Eos 0.8B / Kai 0.6B).
/// Implemented by `FluidUseDecision2Backend` in `JevMac` (Core ML) and `FakeDecision2Backend` in tests.
public protocol Decision2Serving: Sendable {
    var modelName: String { get }
    func answer(state: JSONValue, questions: [Decision2BatchQuestion]) async throws -> Decision2BatchResult
    /// Returns `true` iff every question row fits inside a warmed bucket without loading an unwarmed size.
    func fitsWarmedBudget(state: JSONValue, questions: [Decision2BatchQuestion]) async -> Bool
}

public extension Decision2Serving {
    func fitsWarmedBudget(state: JSONValue, questions: [Decision2BatchQuestion]) async -> Bool { true }
}

// MARK: - Local model preparation lifecycle (for UI "Preparing the local model" state)

public enum LocalModelPreparationState: String, Codable, Sendable, Equatable {
    case notInstalled
    case compilingModel
    case loading
    case warmingUp
    case ready
    case failed
}

public struct LocalModelPreparationUpdate: Codable, Sendable, Equatable {
    public var state: LocalModelPreparationState
    /// Short user-facing status line (e.g. `"Preparing the local model"` during the ~55 s first-run warmup).
    public var message: String
    public var elapsedMs: Double?

    public init(state: LocalModelPreparationState, message: String, elapsedMs: Double? = nil) {
        self.state = state
        self.message = message
        self.elapsedMs = elapsedMs
    }
}

// MARK: - EosDecider configuration

public struct EosDeciderConfig: Codable, Sendable, Equatable {
    public var backendName: String
    /// Voice capture mode. Defaults to `.pushToTalk` (1 Core ML call/step, <300 ms p50 on 8 GB M1).
    /// `.alwaysListening` is **experimental and off by default** (requires `experimentalAlwaysListeningEnabled = true`
    /// and runs two `S128_C256_N32` calls on accepted commands, ~550 ms p50 > 500 ms M1 bar).
    public var captureMode: VoiceCaptureMode
    /// Explicit opt-in flag guarding experimental always-listening mode (off by default).
    public var experimentalAlwaysListeningEnabled: Bool
    /// Hard wall-clock deadline per `decide(_:)` call.
    public var timeoutMs: Int
    /// Below this calibrated probability, a `.candidate` pick escalates to `.askVision`.
    public var actionConfidenceFloor: Double
    /// Minimum probability for `forMe` in experimental `.alwaysListening` mode.
    /// Conservative non-overfit default (`0.25`); calibrate against >=25 diverse background clips before enabling.
    public var forMeThreshold: Double
    /// Minimum probability for `requestComplete` on partial speech (`!utterance.isFinal`).
    public var requestCompleteThreshold: Double
    /// Minimum probability for `taskDone` to report true.
    public var taskDoneThreshold: Double
    /// Minimum calibrated probability required before allowing a shorter sub-span to override a longer
    /// containing span in `SpanSet.payload` (prevents typing truncated prefixes/suffixes).
    public var spanShortOverrideFloor: Double
    /// Minimum calibrated probability for choosing among disjoint non-nested typing spans; below this,
    /// `EosDecider` refuses to guess and returns `.wait`.
    public var spanConfidenceFloor: Double
    /// Post-hoc temperature scaling applied to option distributions (1.0 = unscaled).
    public var calibrationTemperature: Double
    /// Maximum untrusted screen elements serialized into the compact Call B state (keeps `S <= 128` for `S128_C256_N32`).
    public var maxElementsInState: Int
    /// Upper bound on ranked candidates offered in Call B's `action` question (the decider keeps the
    /// largest ranked prefix up to this cap that actually fits the warmed `S128_C256_N32` bucket,
    /// leaving room for `Wait`, `Vision`, `Done`, `risk`, and optional `text_span`).
    public var maxCandidatesPerCall: Int

    /// Fail-closed capture mode resolution:
    /// - `.pushToTalk` -> `.pushToTalk`
    /// - `.alwaysListening` with `experimentalAlwaysListeningEnabled == true` -> `.alwaysListening`
    /// - `.alwaysListening` with `experimentalAlwaysListeningEnabled == false` -> `nil` (fail closed:
    ///   never silently fall back to `.pushToTalk`, because `.pushToTalk` assumes `forMe = true` and
    ///   would treat open-mic background speech as commands).
    public var effectiveCaptureMode: VoiceCaptureMode? {
        switch captureMode {
        case .pushToTalk:
            return .pushToTalk
        case .alwaysListening:
            return experimentalAlwaysListeningEnabled ? .alwaysListening : nil
        }
    }

    public init(
        backendName: String = "eos-0.8b",
        captureMode: VoiceCaptureMode = .pushToTalk,
        experimentalAlwaysListeningEnabled: Bool = false,
        timeoutMs: Int = 2_000,
        actionConfidenceFloor: Double = 0.35,
        forMeThreshold: Double = 0.25,
        requestCompleteThreshold: Double = 0.45,
        taskDoneThreshold: Double = 0.75,
        spanShortOverrideFloor: Double = 0.85,
        spanConfidenceFloor: Double = 0.50,
        calibrationTemperature: Double = 1.0,
        maxElementsInState: Int = 6,
        maxCandidatesPerCall: Int = 20
    ) {
        self.backendName = backendName
        self.captureMode = captureMode
        self.experimentalAlwaysListeningEnabled = experimentalAlwaysListeningEnabled
        self.timeoutMs = max(50, timeoutMs)
        self.actionConfidenceFloor = min(max(actionConfidenceFloor, 0.0), 1.0)
        self.forMeThreshold = min(max(forMeThreshold, 0.0), 1.0)
        self.requestCompleteThreshold = min(max(requestCompleteThreshold, 0.0), 1.0)
        self.taskDoneThreshold = min(max(taskDoneThreshold, 0.0), 1.0)
        self.spanShortOverrideFloor = min(max(spanShortOverrideFloor, 0.0), 1.0)
        self.spanConfidenceFloor = min(max(spanConfidenceFloor, 0.0), 1.0)
        self.calibrationTemperature = max(0.05, calibrationTemperature)
        self.maxElementsInState = max(1, maxElementsInState)
        self.maxCandidatesPerCall = max(2, maxCandidatesPerCall)
    }

    enum CodingKeys: String, CodingKey {
        case backendName, captureMode, experimentalAlwaysListeningEnabled, timeoutMs
        case actionConfidenceFloor, forMeThreshold, requestCompleteThreshold, taskDoneThreshold
        case spanShortOverrideFloor, spanConfidenceFloor, calibrationTemperature
        case maxElementsInState, maxCandidatesPerCall
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            backendName: try c.decodeIfPresent(String.self, forKey: .backendName) ?? "eos-0.8b",
            captureMode: try c.decodeIfPresent(VoiceCaptureMode.self, forKey: .captureMode) ?? .pushToTalk,
            experimentalAlwaysListeningEnabled: try c.decodeIfPresent(Bool.self, forKey: .experimentalAlwaysListeningEnabled) ?? false,
            timeoutMs: try c.decodeIfPresent(Int.self, forKey: .timeoutMs) ?? 2_000,
            actionConfidenceFloor: try c.decodeIfPresent(Double.self, forKey: .actionConfidenceFloor) ?? 0.35,
            forMeThreshold: try c.decodeIfPresent(Double.self, forKey: .forMeThreshold) ?? 0.25,
            requestCompleteThreshold: try c.decodeIfPresent(Double.self, forKey: .requestCompleteThreshold) ?? 0.45,
            taskDoneThreshold: try c.decodeIfPresent(Double.self, forKey: .taskDoneThreshold) ?? 0.75,
            spanShortOverrideFloor: try c.decodeIfPresent(Double.self, forKey: .spanShortOverrideFloor) ?? 0.85,
            spanConfidenceFloor: try c.decodeIfPresent(Double.self, forKey: .spanConfidenceFloor) ?? 0.50,
            calibrationTemperature: try c.decodeIfPresent(Double.self, forKey: .calibrationTemperature) ?? 1.0,
            maxElementsInState: try c.decodeIfPresent(Int.self, forKey: .maxElementsInState) ?? 6,
            maxCandidatesPerCall: try c.decodeIfPresent(Int.self, forKey: .maxCandidatesPerCall) ?? 20
        )
    }
}

// MARK: - EosDecider (conforms to canonical JevCore.Decider)

public final class EosDecider: Decider, Sendable {
    public static let waitOptionKey = "__wait__"
    public static let askVisionOptionKey = "__ask_vision__"
    public static let doneOptionKey = "__done__"
    public static let noneOptionKey = "__none__"

    public var name: String { config.backendName }
    public let capabilities = DeciderCapabilities(
        nativeMultiQuestion: true,
        acceptsImages: false,
        hosted: false
    )

    public let config: EosDeciderConfig
    private let backend: any Decision2Serving
    private let now: @Sendable () -> TimeInterval

    public init(
        backend: any Decision2Serving,
        config: EosDeciderConfig = EosDeciderConfig(),
        now: @escaping @Sendable () -> TimeInterval = { Mono.now() }
    ) {
        self.backend = backend
        self.config = config
        self.now = now
    }

    public func decide(_ batch: DecisionBatch) async throws -> StepDecisions {
        try Task.checkCancellation()
        let startedAt = now()

        return try await withTimeout(ms: config.timeoutMs) {
            try Task.checkCancellation()

            // Fail closed: if `.alwaysListening` was requested without explicit experimental opt-in,
            // NEVER silently fall back to `.pushToTalk` (which assumes `forMe = true` and would turn
            // open-mic background speech into commands). Short-circuit with `forMe = false` and `.wait`
            // without touching the backend or untrusted screen text.
            guard let activeMode = self.config.effectiveCaptureMode else {
                let elapsedMs = max(0, (self.now() - startedAt) * 1000.0)
                return StepDecisions(
                    snapshotId: batch.snapshotId,
                    intentEpoch: batch.intentEpoch,
                    forMe: BoolDecision(value: false, p: 0.0),
                    requestComplete: BoolDecision(value: false, p: 0.0),
                    action: .wait,
                    actionP: 1.0,
                    textSpan: nil,
                    risk: RiskDecision(level: .low, score: 0.0),
                    lastActionWorked: nil,
                    taskDone: BoolDecision(value: false, p: 0.0),
                    preparedNext: nil,
                    backend: self.name,
                    latencyMs: elapsedMs
                )
            }

            let forMe: BoolDecision
            let requestComplete: BoolDecision

            if activeMode == .pushToTalk {
                // Push-to-talk default: user explicitly held the key, so `forMe = true`.
                // Final utterances skip Call A completely (1 Core ML call per step).
                // Partial utterances (`!isFinal`) run `request_complete` in a TRUSTED-ONLY call
                // (never alongside untrusted `ui` screen text, enforcing `docs/SEAMS.md` rule 4).
                forMe = BoolDecision(value: true, p: 1.0)
                if batch.utterance.isFinal {
                    requestComplete = BoolDecision(value: true, p: 1.0)
                } else {
                    let trustedState = Self.buildTrustedState(for: batch)
                    let gateQuestions = Self.buildTrustedGateQuestions(for: batch, includeForMe: false)
                    let gateResult = try await self.backend.answer(state: trustedState, questions: gateQuestions)
                    try Task.checkCancellation()
                    let reqAns = try self.requireAnswer("request_complete", in: gateResult)
                    let reqP = ConfidenceCalibrator.calibrateBinary(reqAns.yesProbability, temperature: self.config.calibrationTemperature)
                    requestComplete = BoolDecision(value: reqP >= self.config.requestCompleteThreshold, p: reqP)
                    if !requestComplete.value {
                        let elapsedMs = max(0, (self.now() - startedAt) * 1000.0)
                        return StepDecisions(
                            snapshotId: batch.snapshotId,
                            intentEpoch: batch.intentEpoch,
                            forMe: forMe,
                            requestComplete: requestComplete,
                            action: .wait,
                            actionP: 1.0 - requestComplete.p,
                            textSpan: nil,
                            risk: RiskDecision(level: .low, score: 0.0),
                            lastActionWorked: nil,
                            taskDone: BoolDecision(value: false, p: 0.0),
                            preparedNext: nil,
                            backend: self.name,
                            latencyMs: elapsedMs
                        )
                    }
                }
            } else {
                // Always-listening mode: Call A uses TRUSTED-ONLY state (`cmd` + `app` + optional `note`).
                // Screen / OCR elements are NEVER included here so prompt injection on screen
                // cannot spoof `forMe` or `requestComplete` (`docs/SEAMS.md` rule 4, `research/11` §4).
                let trustedState = Self.buildTrustedState(for: batch)
                let gateQuestions = Self.buildTrustedGateQuestions(for: batch, includeForMe: true)
                let gateResult = try await self.backend.answer(state: trustedState, questions: gateQuestions)
                try Task.checkCancellation()

                let forMeAns = try self.requireAnswer("for_me", in: gateResult)
                let forMeP = ConfidenceCalibrator.calibrateBinary(forMeAns.yesProbability, temperature: self.config.calibrationTemperature)
                forMe = BoolDecision(value: forMeP >= self.config.forMeThreshold, p: forMeP)

                if batch.utterance.isFinal {
                    requestComplete = BoolDecision(value: true, p: 1.0)
                } else {
                    let reqAns = try self.requireAnswer("request_complete", in: gateResult)
                    let reqP = ConfidenceCalibrator.calibrateBinary(reqAns.yesProbability, temperature: self.config.calibrationTemperature)
                    requestComplete = BoolDecision(value: reqP >= self.config.requestCompleteThreshold, p: reqP)
                }

                // Short-circuit when not addressed to the agent (background speech) or when partial speech
                // is not yet complete — zero exposure to untrusted screen text and lower latency.
                if !forMe.value || (!batch.utterance.isFinal && !requestComplete.value) {
                    let elapsedMs = max(0, (self.now() - startedAt) * 1000.0)
                    return StepDecisions(
                        snapshotId: batch.snapshotId,
                        intentEpoch: batch.intentEpoch,
                        forMe: forMe,
                        requestComplete: requestComplete,
                        action: .wait,
                        actionP: max(1.0 - forMe.p, 1.0 - requestComplete.p),
                        textSpan: nil,
                        risk: RiskDecision(level: .low, score: 0.0),
                        lastActionWorked: nil,
                        taskDone: BoolDecision(value: false, p: 0.0),
                        preparedNext: nil,
                        backend: self.name,
                        latencyMs: elapsedMs
                    )
                }
            }

            // Rank candidates by match to the request (AX label + OCR text + action intent +
            // focused-window/role priors) and keep the largest prefix (up to `maxCandidatesPerCall`,
            // default 20) that actually fits the warmed `S128_C256_N32` bucket alongside
            // `Wait`/`Vision`/`Done`/`risk` (and optional `text_span`).
            let (finalBatch, obsState, obsQuestions) = await self.fitCandidatesToWarmedBudget(for: batch)

            // Call B: Compact observation batch sized for `S128_C256_N32`.
            // Never includes `for_me` or `request_complete`.
            let obsResult = try await self.backend.answer(state: obsState, questions: obsQuestions)
            try Task.checkCancellation()

            let (rawAction, rawActionP, selectedCandidate) = try self.decodeAction(from: obsResult, batch: finalBatch)
            let risk = try self.decodeRisk(from: obsResult)

            // Partial-speech safety rule (`research/11` §4): while `!utterance.isFinal`, never execute
            // incomplete commands or medium/high/critical-risk actions early; wait for the final transcript.
            var finalAction = rawAction
            var finalActionP = rawActionP
            if !batch.utterance.isFinal {
                if !requestComplete.value {
                    finalAction = .wait
                    finalActionP = 1.0 - requestComplete.p
                } else if case .candidate = finalAction {
                    let candidateIsReversible = (selectedCandidate?.tier == .low)
                    if !candidateIsReversible || risk.level >= .medium {
                        finalAction = .wait
                        finalActionP = requestComplete.p
                    }
                }
            }

            // Low-confidence escalation (`docs/SEAMS.md`, `Decider.swift`):
            if case .candidate = finalAction, finalActionP < self.config.actionConfidenceFloor {
                finalAction = .askVision
            }

            // Typed-text span rule (`docs/SEAMS.md` rule 3 + anti-truncation): pick ONLY an exact
            // `SpanSet.payload` entry, prefer the longest containing verbatim span (never type a
            // truncated prefix/suffix), and refuse (`.wait`) if disjoint spans are ambiguous.
            let spanResolution = try self.resolveTypedSpan(
                from: obsResult,
                action: finalAction,
                selectedCandidate: selectedCandidate,
                batch: batch
            )
            let textSpan: String?
            switch spanResolution {
            case .notTyping:
                textSpan = nil
            case .resolved(let spanText):
                textSpan = spanText
            case .ambiguousRefuse(let spanProb):
                finalAction = .wait
                finalActionP = spanProb
                textSpan = nil
            }

            let lastActionWorked: BoolDecision?
            if batch.lastResult != nil {
                let workedAns = try self.requireAnswer("last_action_worked", in: obsResult)
                let workedP = ConfidenceCalibrator.calibrateBinary(workedAns.yesProbability, temperature: self.config.calibrationTemperature)
                lastActionWorked = BoolDecision(value: workedP >= 0.5, p: workedP)
            } else {
                lastActionWorked = nil
            }

            // Task completion: prefer explicit `task_done` if a backend supplied it, otherwise derive
            // from the calibrated `done` option probability inside `action` (saves ~48 suffix tokens).
            let taskDone: BoolDecision
            if let doneAns = obsResult["task_done"] {
                let doneP = ConfidenceCalibrator.calibrateBinary(doneAns.yesProbability, temperature: self.config.calibrationTemperature)
                taskDone = BoolDecision(value: doneP >= self.config.taskDoneThreshold, p: doneP)
            } else {
                let actionAns = try self.requireAnswer("action", in: obsResult)
                let calibrated = ConfidenceCalibrator.calibrateDistribution(actionAns.probabilities, temperature: self.config.calibrationTemperature)
                let doneIdx = actionAns.optionKeys.firstIndex(of: Self.doneOptionKey)
                let doneP = doneIdx.flatMap { $0 < calibrated.count ? calibrated[$0] : nil } ?? 0.0
                taskDone = BoolDecision(value: finalAction == .done || doneP >= self.config.taskDoneThreshold, p: doneP)
            }

            // Speculative next step: only populated when requested, speech is final, and risk < high.
            let preparedNext = self.decodePreparedNext(
                from: obsResult,
                batch: finalBatch,
                currentRisk: risk.level
            )

            let elapsedMs = max(0, (self.now() - startedAt) * 1000.0)
            let decisions = StepDecisions(
                snapshotId: batch.snapshotId,
                intentEpoch: batch.intentEpoch,
                forMe: forMe,
                requestComplete: requestComplete,
                action: finalAction,
                actionP: finalActionP,
                textSpan: textSpan,
                risk: risk,
                lastActionWorked: lastActionWorked,
                taskDone: taskDone,
                preparedNext: preparedNext,
                backend: self.name,
                latencyMs: elapsedMs
            )

            guard decisions.isConsistent(with: batch) else {
                throw DeciderError.malformed("EosDecider produced StepDecisions inconsistent with DecisionBatch \(batch.snapshotId)")
            }
            return decisions
        }
    }

    // MARK: - State & question builders (compact for Core ML `S128_C256_N32` bucket)

    /// Compact trusted-only state for live-listening Call A (zero untrusted screen elements).
    public static func buildTrustedState(for batch: DecisionBatch) -> JSONValue {
        var root: [String: JSONValue] = [
            "cmd": .string(truncate(batch.utterance.rawText, maxChars: 100)),
            "app": .string(truncate(batch.observation.app.name, maxChars: 24)),
        ]
        if !batch.utterance.isFinal {
            root["final"] = .bool(false)
        }
        if !batch.utterance.consumedPrefix.isEmpty {
            root["prefix"] = .string(truncate(batch.utterance.consumedPrefix, maxChars: 48))
        }
        if !batch.customInstructions.isEmpty {
            root["note"] = .string(truncate(batch.customInstructions, maxChars: 48))
        }
        return .object(root)
    }

    /// Trusted-only Call A questions using upstream Decision 2.0 `"No"` / `"Yes"` defaults.
    /// Never shares a call with untrusted screen text (`ui`).
    public static func buildTrustedGateQuestions(
        for batch: DecisionBatch,
        includeForMe: Bool = true
    ) -> [Decision2BatchQuestion] {
        var qs: [Decision2BatchQuestion] = []
        if includeForMe {
            qs.append(
                Decision2BatchQuestion(
                    id: "for_me",
                    spec: .noul(
                        instructions: "Is cmd a command for the Mac?",
                        noLabel: "No",
                        yesLabel: "Yes"
                    )
                )
            )
        }
        if !batch.utterance.isFinal {
            qs.append(
                Decision2BatchQuestion(
                    id: "request_complete",
                    spec: .noul(
                        instructions: "Complete command?",
                        noLabel: "No",
                        yesLabel: "Yes"
                    )
                )
            )
        }
        return qs
    }

    /// Compact Call B observation state sized to stay within `S <= 128` shared-prefix tokens
    /// (`S128_C256_N32`). Keeps trusted `cmd`, frontmost `app`, candidate-prioritized `ui` elements
    /// (secure fields masked to `[secure]`, text truncated to 40 chars), and non-empty optional
    /// context (`final: false`, `note`, `host`, `last`, `verify`).
    ///
    /// Dropped vs full schema (still available to `SafetyGate` and `PreparedStep.check` on `Observation`):
    /// - redundant `candidate_actions` array (already in `action` options)
    /// - per-element `where`, `editable`, `secure: false`, `trusted: false`, `container`
    /// - `bundle_id`, empty `custom_instructions`, default `utterance_is_final: true`
    /// - boilerplate `untrusted_screen_notice` (untrusted framing kept in `action` instructions)
    public static func buildObservationState(for batch: DecisionBatch, maxElements: Int) -> JSONValue {
        let referencedIds = Set(batch.candidates.compactMap(\.targetElementId))
        let prioritized = batch.observation.elements.filter { referencedIds.contains($0.id) }
            + batch.observation.elements.filter { !referencedIds.contains($0.id) }

        let compactUI: [JSONValue] = prioritized.prefix(maxElements).map { el in
            let text = el.secure ? "[secure]" : truncate(el.text, maxChars: 20)
            return .string("\(el.id) \(el.role) \(text)")
        }

        var root: [String: JSONValue] = [
            "cmd": .string(truncate(batch.utterance.rawText, maxChars: 100)),
            "app": .string(truncate(batch.observation.app.name, maxChars: 24)),
            "ui": .array(compactUI),
        ]
        if !batch.utterance.isFinal {
            root["final"] = .bool(false)
        }
        if !batch.customInstructions.isEmpty {
            root["note"] = .string(truncate(batch.customInstructions, maxChars: 48))
        }
        if !batch.observation.recentlyOnScreen.isEmpty {
            root["untrusted_recently_on_screen"] = .array(batch.observation.recentlyOnScreen.map(JSONValue.string))
        }
        if let host = batch.observation.pageHost, !host.isEmpty {
            root["host"] = .string(truncate(host, maxChars: 32))
        }
        if let last = batch.lastResult {
            root["last"] = .string("\(last.status.rawValue): \(truncate(last.detail, maxChars: 32))")
        }
        if let ver = batch.lastVerification {
            root["verify"] = .string("\(ver.outcome.rawValue): \(truncate(ver.observed, maxChars: 32))")
        }
        let hasTypingCandidate = batch.candidates.contains { cand in
            if case .typeText = cand.action { return true }
            return false
        }
        if hasTypingCandidate && batch.spans.payload.count >= 2 {
            root["spans"] = .array(batch.spans.payload.prefix(2).enumerated().map { idx, span in
                .string("\(idx): \(truncate(span.text, maxChars: 36))")
            })
        }
        return .object(root)
    }

    // MARK: - Pre-call candidate ranking for `S128_C256_N32` fit (real screens with up to 40 candidates)

    private static let rankingStopWords: Set<String> = [
        "a", "an", "the", "to", "of", "in", "on", "at", "my", "this", "that",
        "please", "for", "me", "it", "is", "be", "and", "or", "with", "from",
    ]

    private static let interactiveRoles: Set<String> = [
        "button", "menuitem", "tab", "link", "checkbox", "radio", "toolbarbutton",
    ]

    private static let editableRoles: Set<String> = [
        "textbox", "textfield", "searchfield", "textarea", "combobox",
    ]

    private static func rankTokens(_ s: String) -> [String] {
        s.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
    }

    /// Ranks all candidates deterministically against the user's request (AX label & OCR text overlap,
    /// action-verb intent match, focused-window and role priors) and returns them ordered best-first
    /// (ties broken by original reading order).
    public static func rankCandidates(for batch: DecisionBatch) -> [Candidate] {
        guard batch.candidates.count > 1 else { return batch.candidates }

        let rawWords = rankTokens(batch.utterance.rawText)
        let allWords = Set(rawWords)
        let contentWords = Set(rawWords.filter { !rankingStopWords.contains($0) })
        let requestPhrase = " " + rawWords.joined(separator: " ") + " "

        let elementsById = Dictionary(
            batch.observation.elements.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let appTokens = Set(rankTokens(batch.observation.app.name))
        let namesFrontApp = !appTokens.isEmpty && !appTokens.isDisjoint(with: allWords)
        let wantsClose = !allWords.isDisjoint(with: ["close", "quit", "exit", "dismiss"])
        let wantsType = !allWords.isDisjoint(with: ["type", "write", "enter", "fill", "jot", "title", "call", "name", "say"])
        let wantsSearch = !allWords.isDisjoint(with: ["search", "google", "youtube", "wikipedia", "look", "find"])
        let wantsScroll = !allWords.isDisjoint(with: ["scroll", "page", "top", "bottom"])
        let wantsOpen = !allWords.isDisjoint(with: ["open", "switch", "launch", "go", "visit"])
        let hasFocusedField = batch.observation.focusedField != nil

        func matchScore(against text: String) -> Int {
            let toks = rankTokens(text)
            guard !toks.isEmpty else { return 0 }
            var s = 0
            let phrase = " " + toks.joined(separator: " ") + " "
            if toks.count >= 2 && requestPhrase.contains(phrase) {
                s += 80
            } else if toks.count == 1 && contentWords.contains(toks[0]) {
                s += 60
            }
            let tokSet = Set(toks.filter { !rankingStopWords.contains($0) })
            let exactHits = tokSet.intersection(contentWords)
            s += exactHits.count * 30
            if exactHits.isEmpty {
                // Lightweight prefix/stem match (e.g. "closing" <-> "close", "tabs" <-> "tab").
                for t in tokSet where t.count >= 3 {
                    if contentWords.contains(where: { $0.count >= 3 && ($0.hasPrefix(t) || t.hasPrefix($0)) }) {
                        s += 14
                    }
                }
            }
            return s
        }

        let scored: [(index: Int, score: Int, candidate: Candidate)] = batch.candidates.enumerated().map { idx, cand in
            var score = 0
            let el = cand.targetElementId.flatMap { elementsById[$0] }
            let axOrOcrLabel: String = {
                if let el {
                    return el.secure ? "" : el.text
                }
                return cand.label ?? ""
            }()

            // 1. AX label and OCR text match against request words.
            let labelScore = matchScore(against: axOrOcrLabel)
            score += labelScore
            if labelScore > 0, el?.fromPixels == true {
                score += 4
            }

            // 2. Action-type & verb-intent match.
            switch cand.action {
            case .clickElement:
                let labelLower = axOrOcrLabel.lowercased()
                if wantsClose && (labelLower == Element.closeWindowLabel || labelLower.contains("close") || labelLower.contains("quit")) {
                    score += namesFrontApp ? 95 : 75
                }
            case .menuItem(_, let path):
                score += matchScore(against: path)
                let leaf = (path.components(separatedBy: " › ").last ?? path).lowercased()
                if wantsClose && (leaf.contains("close") || leaf.contains("quit")) {
                    score += namesFrontApp ? 90 : 70
                }
            case .workflow, .pim, .systemWorkflow: break // Only the local matcher can offer a workflow.
            case .appleMusicSearch(let name), .spotifySearch(let name): score += 90 + matchScore(against: name)
            case .openFolder(let name): score += 90 + matchScore(against: name)
            case .openFile(let name, _): score += 90 + matchScore(against: name)
            case .openApp(_, let appName):
                let nameScore = matchScore(against: appName)
                score += nameScore + (nameScore > 0 && wantsOpen ? 50 : 0)
            case .closeApp(_, let name): score += 90 + matchScore(against: name)
            case .openSite(_, let label):
                let siteScore = matchScore(against: label)
                score += siteScore + (wantsOpen ? 35 : 0)
            case .webSearch(_, let query, let site):
                score += matchScore(against: query) + matchScore(against: site) + (wantsSearch ? 55 : -8)
            case .typeText(let text, _):
                score += matchScore(against: text)
                if wantsType || wantsSearch {
                    score += 45
                    if hasFocusedField || el?.editable == true { score += 15 }
                } else {
                    score -= 12
                }
            case .newNote:
                if allWords.contains("note") && allWords.contains("new") { score += 70 } else { score -= 5 }
            case .scroll(let dir, _):
                if wantsScroll {
                    let dirMatch = (dir == .up && !allWords.isDisjoint(with: ["up", "top"]))
                        || (dir == .down && !allWords.isDisjoint(with: ["down", "bottom"]))
                    score += dirMatch ? 65 : 25
                } else {
                    score -= 10
                }
            case .goBack:
                score += !allWords.isDisjoint(with: ["back", "previous"]) ? 65 : -8
            case .pressEnter:
                score += !allWords.isDisjoint(with: ["enter", "return", "submit"]) ? 65 : -10
            case .pressEscape:
                score += !allWords.isDisjoint(with: ["escape", "esc", "cancel", "dismiss"]) ? 65 : -10
            case .takePhoto:
                score += !allWords.isDisjoint(with: ["photo", "picture", "camera", "selfie"]) ? 65 : -8
            }

            // 3. Focused-window and role priors.
            if let el {
                let role = el.role.lowercased()
                if interactiveRoles.contains(role) {
                    score += 6
                } else if editableRoles.contains(role) && hasFocusedField {
                    score += 5
                }
            }
            return (idx, score, cand)
        }

        return scored
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.index < rhs.index
            }
            .map(\.candidate)
    }

    /// Returns a batch keeping the top `maxCount` ranked candidates (ordered best-first).
    public static func selectCandidatesForSingleCall(
        for batch: DecisionBatch,
        maxCount: Int
    ) -> DecisionBatch {
        let limit = max(2, maxCount)
        guard batch.candidates.count > limit else { return batch }
        var reduced = batch
        reduced.candidates = Array(rankCandidates(for: batch).prefix(limit))
        return reduced
    }

    /// Keeps the largest ranked prefix of candidates (up to `config.maxCandidatesPerCall`, default 20)
    /// that fits inside the backend's warmed Core ML bucket (`S128_C256_N32`), using binary search
    /// over `backend.fitsWarmedBudget(state:questions:)` so ranking only orders candidates and never
    /// drops valid targets that fit in the prepared size.
    private func fitCandidatesToWarmedBudget(
        for batch: DecisionBatch
    ) async -> (DecisionBatch, JSONValue, [Decision2BatchQuestion]) {
        guard !batch.candidates.isEmpty else {
            let state = Self.buildObservationState(for: batch, maxElements: config.maxElementsInState)
            let qs = Self.buildObservationQuestions(for: batch)
            return (batch, state, qs)
        }

        let cap = min(batch.candidates.count, max(2, config.maxCandidatesPerCall))
        let ranked = batch.candidates.count > 1 ? Self.rankCandidates(for: batch) : batch.candidates

        func buildPayload(k: Int, maxElements: Int) -> (DecisionBatch, JSONValue, [Decision2BatchQuestion]) {
            var sub = batch
            if k < batch.candidates.count {
                sub.candidates = Array(ranked.prefix(k))
            } else if batch.candidates.count > 4 {
                // Keep ranked ordering on larger screens so top matches appear first in `action` and `ui`.
                sub.candidates = ranked
            }
            let state = Self.buildObservationState(for: sub, maxElements: maxElements)
            let qs = Self.buildObservationQuestions(for: sub)
            return (sub, state, qs)
        }

        // Fast path: try keeping up to `cap` candidates at full `maxElementsInState`.
        let fullPayload = buildPayload(k: cap, maxElements: config.maxElementsInState)
        if await backend.fitsWarmedBudget(state: fullPayload.1, questions: fullPayload.2) {
            return fullPayload
        }

        // Find the largest `ui` element count (`maxElementsInState`, 2, or 0) that allows at least 1 candidate to fit.
        var activeMaxElements: Int?
        for elemLimit in [config.maxElementsInState, min(2, config.maxElementsInState), 0] {
            let probe = buildPayload(k: 1, maxElements: elemLimit)
            if await backend.fitsWarmedBudget(state: probe.1, questions: probe.2) {
                activeMaxElements = elemLimit
                break
            }
        }
        guard let maxElements = activeMaxElements else {
            // Even 1 candidate does not fit (or no bucket is warmed yet): return minimal payload so
            // `backend.answer` fails fast with `"too much on screen, be more specific"` or unwarmed error.
            return buildPayload(k: 1, maxElements: 0)
        }

        // Binary search the exact largest `k` in `1...cap` that fits the warmed bucket (`<= 5` fast checks).
        var lo = 1
        var hi = cap
        var best = buildPayload(k: 1, maxElements: maxElements)
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            let probe = buildPayload(k: mid, maxElements: maxElements)
            if await backend.fitsWarmedBudget(state: probe.1, questions: probe.2) {
                lo = mid
                best = probe
            } else {
                hi = mid - 1
            }
        }
        return best
    }

    /// Compact Call B question batch sized to fit `C <= 256` packed suffix tokens (`S128_C256_N32`).
    /// Never includes `for_me` or `request_complete` (both stay strictly in trusted-only Call A).
    public static func buildObservationQuestions(for batch: DecisionBatch) -> [Decision2BatchQuestion] {
        let elementsById = Dictionary(
            batch.observation.elements.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var actionOptions: [Decision2ChoiceOption] = batch.candidates.map { c in
            Decision2ChoiceOption(key: c.id, description: describeCandidate(c, elementsById: elementsById))
        }
        actionOptions.append(Decision2ChoiceOption(key: waitOptionKey, description: "Wait"))
        actionOptions.append(Decision2ChoiceOption(key: askVisionOptionKey, description: "Vision"))
        if batch.lastResult != nil { actionOptions.append(Decision2ChoiceOption(key: doneOptionKey, description: "Done")) }

        var questions: [Decision2BatchQuestion] = [
            Decision2BatchQuestion(
                id: "action",
                spec: .choice(
                    instructions: "Action?",
                    options: actionOptions
                )
            ),
            Decision2BatchQuestion(
                id: "risk",
                spec: .noul(
                    instructions: "Destructive?",
                    noLabel: "No",
                    yesLabel: "Yes"
                )
            ),
        ]

        let hasTypingCandidate = batch.candidates.contains { cand in
            if case .typeText = cand.action { return true }
            return false
        }
        if hasTypingCandidate && batch.spans.payload.count >= 2 {
            let spanOptions = batch.spans.payload.prefix(2).enumerated().map { idx, _ in
                Decision2ChoiceOption(key: "\(idx)", description: "")
            }
            questions.append(
                Decision2BatchQuestion(
                    id: "text_span",
                    spec: .choice(
                        instructions: "Span?",
                        options: spanOptions
                    )
                )
            )
        }

        if batch.lastResult != nil {
            questions.append(
                Decision2BatchQuestion(
                    id: "last_action_worked",
                    spec: .noul(
                        instructions: "Last action worked?",
                        noLabel: "No",
                        yesLabel: "Yes"
                    )
                )
            )
        }

        if batch.includeSpeculativeNext && batch.utterance.isFinal {
            let safeCandidates = batch.candidates.filter { $0.tier == .low }
            if !safeCandidates.isEmpty {
                var nextOptions = safeCandidates.map {
                    Decision2ChoiceOption(key: $0.id, description: truncate($0.summary, maxChars: 40))
                }
                nextOptions.append(Decision2ChoiceOption(key: noneOptionKey, description: "None"))
                questions.append(
                    Decision2BatchQuestion(
                        id: "prepared_next",
                        spec: .choice(
                            instructions: "Next low-risk step?",
                            options: nextOptions
                        )
                    )
                )
            }
        }

        return questions
    }

    private static func describeCandidate(_ candidate: Candidate, elementsById: [String: Element]) -> String {
        if case .clickElement(let id) = candidate.action, let el = elementsById[id] {
            let label = el.secure ? "[secure]" : truncate(el.text, maxChars: 14)
            return "click \(label)"
        }
        if case .typeText(let text, _) = candidate.action {
            return "type \(truncate(text, maxChars: 10))"
        }
        return truncate(candidate.summary, maxChars: 16)
    }

    private static func truncate(_ text: String, maxChars: Int) -> String {
        guard text.count > maxChars, maxChars > 1 else { return text }
        return String(text.prefix(maxChars - 1)) + "…"
    }

    // MARK: - Decoding helpers

    private func requireAnswer(_ id: String, in result: Decision2BatchResult) throws -> Decision2BatchAnswer {
        guard let answer = result[id] else {
            throw DeciderError.malformed("Missing required Decision 2.0 answer '\(id)'")
        }
        return answer
    }

    private func decodeAction(
        from result: Decision2BatchResult,
        batch: DecisionBatch
    ) throws -> (StepAction, Double, Candidate?) {
        let ans = try requireAnswer("action", in: result)
        let calibrated = ConfidenceCalibrator.calibrateDistribution(ans.probabilities, temperature: config.calibrationTemperature)
        let selectedIdx = ans.optionKeys.firstIndex(of: ans.selectedKey)
        let prob = selectedIdx.flatMap { $0 < calibrated.count ? calibrated[$0] : nil } ?? ans.topProbability

        switch ans.selectedKey {
        case Self.waitOptionKey:
            return (.wait, prob, nil)
        case Self.askVisionOptionKey:
            return (.askVision, prob, nil)
        case Self.doneOptionKey:
            return (.done, prob, nil)
        default:
            guard let candidate = batch.candidates.first(where: { $0.id == ans.selectedKey }) else {
                throw DeciderError.malformed("Decider returned unknown candidate id '\(ans.selectedKey)'")
            }
            return (.candidate(id: candidate.id), prob, candidate)
        }
    }

    private func decodeRisk(from result: Decision2BatchResult) throws -> RiskDecision {
        let ans = try requireAnswer("risk", in: result)
        let rawScore: Double
        if ans.optionKeys == ["false", "true"] {
            rawScore = ans.yesProbability
        } else if let expected = ans.expectedScore {
            // Decision 2.0 `score` returns 0...(levels-1); normalize to 0...1.
            rawScore = ans.probabilities.count > 1
                ? expected / Double(ans.probabilities.count - 1)
                : expected
        } else {
            let probs = ans.probabilities
            let denom = Double(max(1, probs.count - 1))
            rawScore = probs.enumerated().reduce(0.0) { acc, pair in
                acc + (Double(pair.offset) / denom) * pair.element
            }
        }
        let clamped = min(max(rawScore, 0.0), 1.0)
        let level: RiskLevel
        switch clamped {
        case ..<0.25: level = .low
        case ..<0.55: level = .medium
        case ..<0.80: level = .high
        default: level = .critical
        }
        return RiskDecision(level: level, score: clamped)
    }

    private enum SpanResolution {
        case notTyping
        case resolved(String)
        case ambiguousRefuse(Double)
    }

    private static func spanContains(_ outer: SpanCandidate, _ inner: SpanCandidate) -> Bool {
        guard outer.text.count >= inner.text.count else { return false }
        if outer.text == inner.text { return true }
        let rangeContains = outer.range.lowerBound <= inner.range.lowerBound
            && outer.range.upperBound >= inner.range.upperBound
        return rangeContains || outer.text.contains(inner.text)
    }

    private static func candidateTextContains(
        _ candidateText: String,
        span: SpanCandidate,
        candidateSpan: SpanCandidate?
    ) -> Bool {
        if let candidateSpan {
            return spanContains(candidateSpan, span)
        }
        return candidateText.count >= span.text.count && candidateText.contains(span.text)
    }

    private func resolveTypedSpan(
        from result: Decision2BatchResult,
        action: StepAction,
        selectedCandidate: Candidate?,
        batch: DecisionBatch
    ) throws -> SpanResolution {
        guard case .candidate = action, let candidate = selectedCandidate else { return .notTyping }
        guard case .typeText(let candidateText, _) = candidate.action else { return .notTyping }

        let allSpans = batch.spans.payload
        guard !allSpans.isEmpty else { return .ambiguousRefuse(0.0) }
        let candidateSpan = allSpans.first(where: { $0.text == candidateText })

        if let spanAns = result["text_span"] {
            let picked: SpanCandidate
            if let idx = Int(spanAns.selectedKey), allSpans.indices.contains(idx) {
                picked = allSpans[idx]
            } else if let matched = allSpans.first(where: { $0.text == spanAns.selectedKey }) {
                picked = matched
            } else {
                throw DeciderError.malformed("Decider returned text_span not present in DecisionBatch.spans")
            }

            let calibrated = ConfidenceCalibrator.calibrateDistribution(
                spanAns.probabilities,
                temperature: config.calibrationTemperature
            )
            let selectedIdx = spanAns.optionKeys.firstIndex(of: spanAns.selectedKey)
            let pickedProb = selectedIdx.flatMap { $0 < calibrated.count ? calibrated[$0] : nil } ?? spanAns.topProbability

            // Aggregate probability mass across spans nested with `target` (sub/super-spans of the
            // same payload) so `Spans.extract`'s overlapping trigger/filler variants do not look like
            // disjoint ambiguity, while genuinely disjoint spans ("alpha" vs "beta") still refuse below floor.
            func nestedProbabilityMass(around target: SpanCandidate) -> Double {
                var mass = 0.0
                for (i, key) in spanAns.optionKeys.enumerated() where i < calibrated.count {
                    let optSpan: SpanCandidate?
                    if let idx = Int(key), allSpans.indices.contains(idx) {
                        optSpan = allSpans[idx]
                    } else {
                        optSpan = allSpans.first(where: { $0.text == key })
                    }
                    if let optSpan, Self.spanContains(optSpan, target) || Self.spanContains(target, optSpan) {
                        mass += calibrated[i]
                    }
                }
                return max(mass, pickedProb)
            }

            // Anti-truncation bounded by `picked ⊆ result ⊆ candidateText`:
            // 1. If `picked ⊆ candidateText`, widen `picked` only to the longest verbatim span
            //    still contained inside `candidateText` (never widening past `candidateText` into
            //    the full command or trailing filler emitted by `Spans.extract`).
            if Self.candidateTextContains(candidateText, span: picked, candidateSpan: candidateSpan) {
                let longestContainingWithinCandidate = allSpans
                    .filter { other in
                        other.text.count > picked.text.count
                            && Self.spanContains(other, picked)
                            && Self.candidateTextContains(candidateText, span: other, candidateSpan: candidateSpan)
                    }
                    .max(by: { $0.text.count < $1.text.count })

                if let longer = longestContainingWithinCandidate {
                    return .resolved(longer.text)
                }

                if allSpans.count >= 2 && nestedProbabilityMass(around: picked) < config.spanConfidenceFloor {
                    return .ambiguousRefuse(pickedProb)
                }
                return .resolved(picked.text)
            }

            // 2. If `picked` strictly wraps `candidateSpan` (e.g. model picked the full utterance
            //    `"type hello world"` or filler-unstripped `"hello please"` from `Spans.extract`),
            //    clamp back to `candidateSpan.text` so we never type the command verb or filler.
            if let candidateSpan, Self.spanContains(picked, candidateSpan) {
                return .resolved(candidateSpan.text)
            }

            // 3. Disjoint span outside `candidateText`: refuse if uncertain, otherwise accept verbatim span.
            if allSpans.count >= 2 && nestedProbabilityMass(around: picked) < config.spanConfidenceFloor {
                return .ambiguousRefuse(pickedProb)
            }
            return .resolved(picked.text)
        }

        // Fallback when no `text_span` question was answered: return the candidate's own verbatim
        // span directly — NEVER widen past `candidateText` into the full utterance.
        if let candidateSpan {
            return .resolved(candidateSpan.text)
        }
        if allSpans.count == 1 {
            return .resolved(allSpans[0].text)
        }
        return .ambiguousRefuse(0.0)
    }

    private func decodePreparedNext(
        from result: Decision2BatchResult,
        batch: DecisionBatch,
        currentRisk: RiskLevel
    ) -> PreparedStep? {
        guard batch.includeSpeculativeNext, batch.utterance.isFinal, currentRisk < .high else { return nil }
        guard let nextAns = result["prepared_next"], nextAns.selectedKey != Self.noneOptionKey else { return nil }
        guard let candidate = batch.candidates.first(where: { $0.id == nextAns.selectedKey && $0.tier == .low }) else {
            return nil
        }
        let targetFP = candidate.targetElementId.flatMap { targetId in
            batch.observation.elements.first(where: { $0.id == targetId }).map(ElementFingerprint.init)
        }
        return PreparedStep(
            basedOnSnapshotId: batch.snapshotId,
            intentEpoch: batch.intentEpoch,
            expectedBundleId: batch.observation.app.bundleId,
            expectedTarget: targetFP,
            candidate: candidate,
            risk: .low,
            preparedAt: now()
        )
    }

    private func withTimeout<T: Sendable>(
        ms: Int,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try await operation()
            }
            group.addTask {
                try await Task.sleep(for: .milliseconds(ms))
                throw DeciderError.timedOut(afterMs: ms)
            }
            defer { group.cancelAll() }
            do {
                guard let value = try await group.next() else {
                    throw DeciderError.cancelled
                }
                return value
            } catch is CancellationError {
                throw DeciderError.cancelled
            }
        }
    }
}

// MARK: - Confidence calibration (temperature scaling, Brier score, ECE)

public struct CalibrationSample: Codable, Sendable, Equatable {
    public var predictedProbability: Double
    public var correct: Bool
    public init(predictedProbability: Double, correct: Bool) {
        self.predictedProbability = min(max(predictedProbability, 1e-6), 1.0 - 1e-6)
        self.correct = correct
    }
}

public struct CalibrationMetrics: Codable, Sendable, Equatable {
    public var count: Int
    public var brierScore: Double
    public var expectedCalibrationError: Double
    public var temperature: Double

    public init(count: Int, brierScore: Double, expectedCalibrationError: Double, temperature: Double) {
        self.count = count
        self.brierScore = brierScore
        self.expectedCalibrationError = expectedCalibrationError
        self.temperature = temperature
    }
}

public enum ConfidenceCalibrator {
    /// Applies temperature scaling in logit space to a binary probability.
    public static func calibrateBinary(_ p: Double, temperature: Double) -> Double {
        let t = max(0.05, temperature)
        let clipped = min(max(p, 1e-6), 1.0 - 1e-6)
        if abs(t - 1.0) < 1e-9 { return clipped }
        let logit = log(clipped / (1.0 - clipped)) / t
        return 1.0 / (1.0 + exp(-logit))
    }

    /// Applies temperature scaling in log-probability space to a categorical distribution.
    public static func calibrateDistribution(_ probs: [Double], temperature: Double) -> [Double] {
        guard !probs.isEmpty else { return [] }
        let t = max(0.05, temperature)
        if abs(t - 1.0) < 1e-9 { return probs }
        let scaled = probs.map { log(max($0, 1e-9)) / t }
        let maxLogit = scaled.max() ?? 0.0
        let exps = scaled.map { exp($0 - maxLogit) }
        let sum = exps.reduce(0.0, +)
        guard sum > 0 else { return probs }
        return exps.map { $0 / sum }
    }

    public static func evaluate(_ samples: [CalibrationSample], temperature: Double = 1.0, bins: Int = 10) -> CalibrationMetrics {
        guard !samples.isEmpty else {
            return CalibrationMetrics(count: 0, brierScore: 0, expectedCalibrationError: 0, temperature: temperature)
        }
        let n = Double(samples.count)
        let adjusted = samples.map { s in
            (p: calibrateBinary(s.predictedProbability, temperature: temperature), y: s.correct ? 1.0 : 0.0)
        }
        let brier = adjusted.reduce(0.0) { acc, item in
            let diff = item.p - item.y
            return acc + diff * diff
        } / n

        let binCount = max(1, bins)
        var ece = 0.0
        for b in 0..<binCount {
            let low = Double(b) / Double(binCount)
            let high = Double(b + 1) / Double(binCount)
            let members = adjusted.filter { item in
                b == binCount - 1 ? (item.p >= low && item.p <= high) : (item.p >= low && item.p < high)
            }
            guard !members.isEmpty else { continue }
            let avgConf = members.reduce(0.0) { $0 + $1.p } / Double(members.count)
            let avgAcc = members.reduce(0.0) { $0 + $1.y } / Double(members.count)
            ece += (Double(members.count) / n) * abs(avgConf - avgAcc)
        }
        return CalibrationMetrics(count: samples.count, brierScore: brier, expectedCalibrationError: ece, temperature: temperature)
    }

    /// Grid-searches temperature in `0.25...4.0` to minimize Brier score on held-out calibration samples.
    public static func fitTemperature(for samples: [CalibrationSample]) -> CalibrationMetrics {
        guard !samples.isEmpty else {
            return CalibrationMetrics(count: 0, brierScore: 0, expectedCalibrationError: 0, temperature: 1.0)
        }
        var best = evaluate(samples, temperature: 1.0)
        var t = 0.25
        while t <= 4.001 {
            let candidate = evaluate(samples, temperature: t)
            if candidate.brierScore < best.brierScore {
                best = candidate
            }
            t += 0.05
        }
        return best
    }
}

// MARK: - Deterministic fake Decision2Serving backend for CI tests & replay

public actor FakeDecision2Backend: Decision2Serving {
    public struct RecordedCall: Sendable, Equatable {
        public var state: JSONValue
        public var questions: [Decision2BatchQuestion]
    }

    public nonisolated let modelName: String
    public private(set) var recordedCalls: [RecordedCall] = []
    private let delayMs: Int
    private let handler: @Sendable (JSONValue, [Decision2BatchQuestion]) throws -> Decision2BatchResult

    public init(
        modelName: String = "fake-eos-0.8b",
        delayMs: Int = 0,
        handler: @escaping @Sendable (JSONValue, [Decision2BatchQuestion]) throws -> Decision2BatchResult
    ) {
        self.modelName = modelName
        self.delayMs = max(0, delayMs)
        self.handler = handler
    }

    public func answer(state: JSONValue, questions: [Decision2BatchQuestion]) async throws -> Decision2BatchResult {
        recordedCalls.append(RecordedCall(state: state, questions: questions))
        if delayMs > 0 {
            try await Task.sleep(for: .milliseconds(delayMs))
        }
        try Task.checkCancellation()
        return try handler(state, questions)
    }

    public func reset() {
        recordedCalls.removeAll()
    }
}
