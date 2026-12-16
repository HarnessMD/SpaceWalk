import CoreML
import Foundation
import JevCore

// Live FluidUse Decision 2.0 (Eos 0.8B) Core ML backend for `EosDecider`.
// Loads weights ONLY from a local directory (defaulting to a shared external folder outside
// every worktree, e.g. `/Users/chaitanya/Documents/Space Walk/models/decision-2.0-eos-coreml`).
// Never downloads weights implicitly during `answer(...)`; call `ensureWeightsDownloaded(...)`
// explicitly after checking disk headroom.

@available(macOS 15.0, *)
public actor FluidUseDecision2Backend: Decision2Serving {
    public nonisolated let modelName: String
    public nonisolated let model: Decision2Model
    public nonisolated let modelsRootDirectory: URL
    public nonisolated let computeUnits: MLComputeUnits

    private var manager: Decision2Manager?
    public private(set) var preparationState: LocalModelPreparationState = .notInstalled

    public init(
        model: Decision2Model = .eos,
        modelsRootDirectory: URL,
        computeUnits: MLComputeUnits = .cpuAndGPU
    ) {
        self.model = model
        self.modelName = model == .eos ? "eos-0.8b" : "kai-0.6b"
        self.modelsRootDirectory = modelsRootDirectory
        self.computeUnits = computeUnits
    }

    /// Resolves the snapshot directory on disk if installed; returns `nil` without network I/O.
    public nonisolated func installedSnapshotDirectory() -> URL? {
        Decision2ModelStore.installedDirectory(for: model, cacheDirectory: modelsRootDirectory)
    }

    /// Explicitly downloads and SHA-256 verifies the pinned Core ML snapshot into `modelsRootDirectory`.
    ///
    /// - Important: Must be called **only** from a consented onboarding step (or explicit user-initiated
    ///   download in Settings) after verifying disk headroom — never automatically at app launch and
    ///   never implicitly from `answer(...)`.
    public static func ensureWeightsDownloaded(
        model: Decision2Model = .eos,
        modelsRootDirectory: URL,
        progress: Decision2ModelStore.Progress? = nil
    ) async throws -> URL {
        try await Decision2ModelStore.ensure(model, cacheDirectory: modelsRootDirectory, progress: progress)
    }

    /// Runs the full local model preparation sequence (compile if needed -> load -> warm `S128_C256_N32`)
    /// while reporting visible progress updates for the UI (`"Preparing the local model"` during the
    /// ~55 s first-run Metal/E5RT warmup on 8 GB Apple Silicon). Never downloads weights.
    public func prepare(
        onStateChange: (@Sendable (LocalModelPreparationUpdate) -> Void)? = nil
    ) async throws {
        if preparationState == .ready, manager != nil {
            onStateChange?(LocalModelPreparationUpdate(state: .ready, message: "Local model ready", elapsedMs: 0))
            return
        }
        let started = Mono.now()
        guard let snapshotDir = installedSnapshotDirectory() else {
            preparationState = .notInstalled
            let msg = "Local model weights not installed"
            onStateChange?(LocalModelPreparationUpdate(state: .notInstalled, message: msg))
            throw DeciderError.unavailable(
                "FluidUse \(model.rawValue) weights not installed at \(modelsRootDirectory.path)"
            )
        }

        let compiledName = model == .eos ? "Decision2EosPacked.mlmodelc" : "Decision2KaiPacked.mlmodelc"
        let hasCompiled = FileManager.default.fileExists(
            atPath: snapshotDir.appendingPathComponent(compiledName).path
        )

        do {
            if hasCompiled {
                preparationState = .loading
                onStateChange?(LocalModelPreparationUpdate(state: .loading, message: "Preparing the local model"))
            } else {
                preparationState = .compilingModel
                onStateChange?(LocalModelPreparationUpdate(state: .compilingModel, message: "Preparing the local model"))
            }
            try await loadIfInstalled()

            preparationState = .warmingUp
            onStateChange?(LocalModelPreparationUpdate(
                state: .warmingUp,
                message: "Preparing the local model",
                elapsedMs: (Mono.now() - started) * 1000.0
            ))
            try await warmSmallestBucket()

            let totalMs = max(0, (Mono.now() - started) * 1000.0)
            preparationState = .ready
            onStateChange?(LocalModelPreparationUpdate(
                state: .ready,
                message: "Local model ready",
                elapsedMs: totalMs
            ))
        } catch {
            preparationState = .failed
            onStateChange?(LocalModelPreparationUpdate(
                state: .failed,
                message: "Local model unavailable",
                elapsedMs: max(0, (Mono.now() - started) * 1000.0)
            ))
            throw error
        }
    }

    /// Pre-loads the Core ML model from disk. Throws `DeciderError.unavailable` if weights are missing.
    public func loadIfInstalled() async throws {
        if manager != nil { return }
        guard let snapshotDir = installedSnapshotDirectory() else {
            throw DeciderError.unavailable(
                "FluidUse \(model.rawValue) weights not installed at \(modelsRootDirectory.path)"
            )
        }
        do {
            manager = try await Decision2Manager.load(from: snapshotDir, computeUnits: computeUnits)
        } catch {
            throw DeciderError.unavailable("Failed to load FluidUse \(model.rawValue): \(error.localizedDescription)")
        }
    }

    /// Warms only the smallest Core ML function bucket (`S128_C256_N32`) so one-time Metal/E5RT
    /// pipeline specialization finishes outside per-step decision timeouts without compiling larger buckets.
    public func warmSmallestBucket() async throws {
        if manager == nil {
            try await loadIfInstalled()
        }
        guard let manager else {
            throw DeciderError.unavailable("FluidUse Decision2Manager not loaded")
        }
        try await manager.warmSmallest()
    }

    /// Returns the Core ML function bucket names that have been warmed on this backend.
    public func warmedBuckets() async -> [String] {
        guard let manager else { return [] }
        return await manager.warmedFunctions()
    }

    /// Inspects token counts and the planned Core ML bucket(s) for a state + question batch without running inference.
    public func inspectPlan(
        state: JSONValue,
        questions: [Decision2BatchQuestion],
        warmedOnly: Bool = false
    ) async throws -> (prefixTokens: Int, suffixTokens: Int, optionSlots: Int, buckets: [String]) {
        if manager == nil {
            try await loadIfInstalled()
        }
        guard let manager else {
            throw DeciderError.unavailable("FluidUse Decision2Manager not loaded")
        }
        let orderedState = Self.toOrderedJSON(state)
        let d2Questions: [(id: String, question: Decision2Question)] = questions.map {
            (id: $0.id, question: Self.toDecision2Question($0.spec))
        }
        let allowed: Set<String>? = warmedOnly ? Set(await manager.warmedFunctions()) : nil
        return try manager.planSummary(state: orderedState, questions: d2Questions, allowedNames: allowed)
    }

    /// Returns `true` iff every question row fits inside a warmed Core ML bucket without loading an unwarmed size.
    public func fitsWarmedBudget(state: JSONValue, questions: [Decision2BatchQuestion]) async -> Bool {
        guard let manager else { return false }
        let warmed = await manager.warmedFunctions()
        guard !warmed.isEmpty else { return false }
        let orderedState = Self.toOrderedJSON(state)
        let d2Questions: [(id: String, question: Decision2Question)] = questions.map {
            (id: $0.id, question: Self.toDecision2Question($0.spec))
        }
        return (try? manager.planSummary(state: orderedState, questions: d2Questions, allowedNames: Set(warmed))) != nil
    }

    public func answer(state: JSONValue, questions: [Decision2BatchQuestion]) async throws -> Decision2BatchResult {
        try Task.checkCancellation()
        if manager == nil {
            try await loadIfInstalled()
        }
        guard let manager else {
            throw DeciderError.unavailable("FluidUse Decision2Manager not loaded")
        }

        let started = Mono.now()
        let orderedState = Self.toOrderedJSON(state)
        let d2Questions: [(id: String, question: Decision2Question)] = questions.map { q in
            (id: q.id, question: Self.toDecision2Question(q.spec))
        }

        let result: Decision2Result
        do {
            // Never load an unwarmed Core ML bucket on demand (avoids multi-minute E5RT shader
            // specialization and multi-GB cache growth on 8 GB Apple Silicon). Fails immediately if
            // the request does not fit in a warmed bucket.
            result = try await manager.answer(state: orderedState, questions: d2Questions, warmedOnly: true)
        } catch is CancellationError {
            throw DeciderError.cancelled
        } catch Decision2Error.tooLong {
            throw DeciderError.unavailable("too much on screen, be more specific")
        } catch {
            throw DeciderError.unavailable("FluidUse Decision 2.0 inference failed: \(error.localizedDescription)")
        }

        let elapsedMs = max(0, (Mono.now() - started) * 1000.0)
        let mapped: [Decision2BatchAnswer] = result.answers.map { ans in
            Decision2BatchAnswer(
                id: ans.id,
                selectedKey: ans.choice,
                probabilities: ans.probabilities,
                optionKeys: ans.keys,
                expectedScore: ans.score ?? ans.yes
            )
        }

        return Decision2BatchResult(
            answers: mapped,
            inputTokens: result.inputTokens,
            calls: result.calls,
            latencyMs: elapsedMs
        )
    }

    // MARK: - Type bridges (deterministic key ordering for stable prefix tokenization)

    public static func toOrderedJSON(_ value: JSONValue) -> OrderedJSON {
        switch value {
        case .null:
            return .null
        case .bool(let b):
            return .bool(b)
        case .number(let n):
            return .number(n)
        case .string(let s):
            return .string(s)
        case .array(let items):
            return .array(items.map(toOrderedJSON))
        case .object(let dict):
            let sorted = dict.keys.sorted().map { key in
                (key: key, value: toOrderedJSON(dict[key]!))
            }
            return .object(sorted)
        }
    }

    static func toDecision2Question(_ spec: Decision2QuestionSpec) -> Decision2Question {
        switch spec {
        case .choice(let instructions, let options):
            return .choice(
                instructions: .string(instructions),
                options: options.map { (key: $0.key, description: $0.description.isEmpty ? .null : .string($0.description)) }
            )
        case .noul(let instructions, let noLabel, let yesLabel):
            return .noul(
                instructions: .string(instructions),
                no: .string(noLabel),
                yes: .string(yesLabel)
            )
        case .score(let instructions, let levels):
            return .score(
                instructions: .string(instructions),
                levels: levels.map { .string($0) }
            )
        }
    }
}
