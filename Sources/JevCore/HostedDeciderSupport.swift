import Foundation
import os

// Shared infrastructure for the Phase 3 swappable hosted Decider requirement
// (`research/10-build-path.md` §5, items 1-6):
// 1. Local Eos 0.8B is always the default (no hidden hosted default).
// 2. Swapping to hosted Jev or gpt-6-luna takes effect on the next step, no restart.
// 3. Keys live in the Keychain (`CredentialStoring`) and are validated before save/activation.
// 4. Cost cap and payload disclosure (`DeciderBackendID`, `HostedCostTracker`).
// 5. Realtime hosted steps never start a fallback. Timeouts propagate to every caller.

// MARK: - Backend catalog & disclosure

public enum DeciderBackendID: String, Codable, Sendable, CaseIterable, Equatable {
    case eos = "eos-0.8b"
    case jev = "jev"
    case gpt6Luna = "gpt-6-luna"
    case geminiDecision2 = "gemini-decision-2"

    public var isHosted: Bool { self != .eos }

    public var displayName: String {
        switch self {
        case .eos: "Eos 0.8B"
        case .jev: "Jev"
        case .gpt6Luna: "gpt-6-luna"
        case .geminiDecision2: "Gemini Decision 2"
        }
    }

    public var providerName: String {
        switch self {
        case .eos: "Local"
        case .jev: "TypeSafe"
        case .gpt6Luna: "OpenAI"
        case .geminiDecision2: "Google"
        }
    }

    /// Active-use hourly cost estimates from `research/11-parallel-decider.md` §4 and
    /// `research/12-gemini-decision-2.md` §3 (180 packed steps/hr × 1,500 input tokens).
    public var estimatedActiveHourlyUSD: Double {
        switch self {
        case .eos: 0.0
        case .jev: 0.011
        case .gpt6Luna: 0.027
        case .geminiDecision2: 0.027
        }
    }

    public var pricePerMillionInputTokensUSD: Double {
        switch self {
        case .eos: 0.0
        case .jev: 0.042
        case .gpt6Luna: 0.10
        case .geminiDecision2: 0.10
        }
    }

    public var pricePerMillionOutputTokensUSD: Double {
        switch self {
        case .eos: 0.0
        case .jev: 0.0
        case .gpt6Luna: 0.50
        case .geminiDecision2: 0.0
        }
    }

    public var disclosedPayloadSummary: String {
        switch self {
        case .eos:
            "Everyday decisions stay on this Mac. With a saved Google or OpenAI key, complex or failed requests send your words, step history and visible window text, plus a window picture if Vision is on. Writing can use a saved Google or OpenAI key for instructions, selected text and the single message you reply to in Mail or Messages."
        case .jev, .gpt6Luna:
            "Each step sends \(providerName) the text from the screen and accessibility tree (secure fields masked), plus your words and custom instructions. No screenshots."
        case .geminiDecision2:
            "Each step sends Google the text from the screen and accessibility tree (secure fields masked, withheld controls excluded), plus your words and custom instructions. No screenshots. With a free Google key, Google may use this to improve its products, and SpaceWalk can’t tell a free key from a paid one."
        }
    }
}

// MARK: - Keychain / credential storage & validation

public enum CredentialStoreError: Error, CustomStringConvertible, Sendable, Equatable {
    case emptyKey
    case storageFailure(status: Int32, message: String)

    public var description: String {
        switch self {
        case .emptyKey: "API key cannot be empty"
        case .storageFailure(let status, let message): "credential store error (\(status)): \(message)"
        }
    }
}

/// Abstract credential store: `KeychainCredentialStore` in `JevMac` (macOS Keychain) and
/// `InMemoryCredentialStore` in tests. Keys are never stored in `.env` or logged.
public protocol CredentialStoring: Sendable {
    func save(key: String, for backend: DeciderBackendID) async throws
    func load(for backend: DeciderBackendID) async throws -> String?
    func delete(for backend: DeciderBackendID) async throws
    func hasKey(for backend: DeciderBackendID) async -> Bool
}

public actor InMemoryCredentialStore: CredentialStoring {
    private var secrets: [DeciderBackendID: String] = [:]

    public init(initial: [DeciderBackendID: String] = [:]) {
        self.secrets = initial
    }

    public func save(key: String, for backend: DeciderBackendID) async throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw CredentialStoreError.emptyKey }
        secrets[backend] = trimmed
    }

    public func load(for backend: DeciderBackendID) async throws -> String? {
        secrets[backend]
    }

    public func delete(for backend: DeciderBackendID) async throws {
        secrets.removeValue(forKey: backend)
    }

    public func hasKey(for backend: DeciderBackendID) async -> Bool {
        if let k = secrets[backend], !k.isEmpty { return true }
        return false
    }
}

/// Verifies a candidate hosted API key with its provider (sending ONLY the key header, zero
/// screen/user data) before saving to Keychain or activating.
public protocol HostedKeyValidating: Sendable {
    func validate(apiKey: String) async -> Bool
}

// MARK: - Daily cost cap

public struct HostedCostSnapshot: Codable, Sendable, Equatable {
    public var dayUTC: String
    public var dailySpendUSD: Double
    public var dailyCapCents: Int
    public var dailyCapUSD: Double
    public var callCount: Int
    public var capReached: Bool

    public init(
        dayUTC: String,
        dailySpendUSD: Double,
        dailyCapCents: Int,
        dailyCapUSD: Double,
        callCount: Int,
        capReached: Bool
    ) {
        self.dayUTC = dayUTC
        self.dailySpendUSD = dailySpendUSD
        self.dailyCapCents = dailyCapCents
        self.dailyCapUSD = dailyCapUSD
        self.callCount = callCount
        self.capReached = capReached
    }
}

/// Enforces a daily USD spend cap on hosted decider calls, resetting each UTC calendar day.
public actor HostedCostTracker {
    public static let defaultDailyCapCents = 500 // US $5 / day

    private let now: @Sendable () -> Date
    private var dailyCapCents: Int
    private var currentDayUTC: String
    private var dailySpendUSD: Double = 0
    private var visionSpendUSD: Double = 0
    private let visionCapUSD: Double
    private var callCount: Int = 0

    public init(
        dailyCapCents: Int = HostedCostTracker.defaultDailyCapCents,
        visionCapUSD: Double = 1,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.dailyCapCents = max(0, dailyCapCents)
        self.visionCapUSD = visionCapUSD
        self.now = now
        self.currentDayUTC = Self.utcDayString(now())
    }

    public func setDailyCapCents(_ cents: Int) {
        dailyCapCents = max(0, cents)
    }

    /// True if another hosted call is allowed under the current daily cap.
    public func canSpend() -> Bool {
        rolloverIfNeeded()
        let cap = Double(dailyCapCents) / 100.0
        return cap > 0 && dailySpendUSD < cap
    }

    // Budget one packed request (research/18) before sending it. A cancelled call
    // retains the estimate. A reply replaces it with actual usage in the same UTC day.
    fileprivate struct Reservation: Sendable {
        let day: String
        let cost: Double
    }
    @TaskLocal fileprivate static var reservation: Reservation?

    fileprivate func reserve(_ backend: DeciderBackendID) -> Reservation? {
        rolloverIfNeeded()
        let cost = 5300.0 / 1_000_000 * backend.pricePerMillionInputTokensUSD
        guard dailySpendUSD + cost <= Double(dailyCapCents) / 100 else { return nil }
        dailySpendUSD += cost
        callCount += 1
        return Reservation(day: currentDayUTC, cost: cost)
    }

    /// Records token usage from one completed hosted call and returns that call's USD cost.
    @discardableResult
    public func recordUsage(backend: DeciderBackendID, inputTokens: Int, outputTokens: Int) -> Double {
        rolloverIfNeeded()
        let inCost = (Double(max(0, inputTokens)) / 1_000_000.0) * backend.pricePerMillionInputTokensUSD
        let outCost = (Double(max(0, outputTokens)) / 1_000_000.0) * backend.pricePerMillionOutputTokensUSD
        let cost = inCost + outCost
        if let reservation = Self.reservation {
            guard !Task.isCancelled, reservation.day == currentDayUTC else { return reservation.cost }
            dailySpendUSD += cost - reservation.cost
        } else {
            dailySpendUSD += cost
            callCount += 1
        }
        return cost
    }

    struct HardReservation: Sendable {
        let backend: DeciderBackendID
        let day: String
        let estimated: Double
        let vision: Bool
    }

    // Use the configured provider rates. Reserve before dispatch and retain the estimate on transport failure.
    func reserveHard(bytes: Int, backend: DeciderBackendID, vision: Bool, outputLimit: Int) -> HardReservation? {
        rolloverIfNeeded()
        let estimate = (Double(bytes) * backend.pricePerMillionInputTokensUSD + Double(outputLimit) * backend.pricePerMillionOutputTokensUSD) / 1_000_000
        guard dailySpendUSD + estimate <= Double(dailyCapCents) / 100, !vision || visionSpendUSD + estimate <= 1 else { return nil }
        dailySpendUSD += estimate
        if vision { visionSpendUSD += estimate }
        callCount += 1
        return HardReservation(backend: backend, day: currentDayUTC, estimated: estimate, vision: vision)
    }

    func settleHard(_ reservation: HardReservation, input: Int, output: Int) {
        rolloverIfNeeded()
        guard reservation.day == currentDayUTC, input >= 0, output >= 0 else { return }
        let actual = (Double(input) * reservation.backend.pricePerMillionInputTokensUSD
                      + Double(output) * reservation.backend.pricePerMillionOutputTokensUSD) / 1_000_000
        dailySpendUSD += actual - reservation.estimated
        if reservation.vision { visionSpendUSD += actual - reservation.estimated }
    }

    // 12 KB of UTF-8 plus instructions and 512 output tokens. Retain on cancellation.
    private static let writingReserve = 0.002
    func reserveWriting() -> String? {
        rolloverIfNeeded()
        guard dailySpendUSD + Self.writingReserve <= Double(dailyCapCents) / 100 else { return nil }
        dailySpendUSD += Self.writingReserve
        callCount += 1
        return currentDayUTC
    }

    func settleWriting(day: String, actual: Double) {
        rolloverIfNeeded()
        if day == currentDayUTC { dailySpendUSD += actual - Self.writingReserve }
    }

    /// Charge both limits atomically. Keep the reservation if usage never arrives.
    func reserveVision(usd: Double) -> String? {
        rolloverIfNeeded()
        guard usd > 0, visionSpendUSD + usd <= 1,
              dailySpendUSD + usd <= Double(dailyCapCents) / 100 else { return nil }
        visionSpendUSD += usd
        dailySpendUSD += usd
        callCount += 1
        return currentDayUTC
    }

    func settleVision(day: String, reserved: Double, actual: Double) {
        rolloverIfNeeded()
        guard day == currentDayUTC, actual.isFinite, actual > 0 else { return }
        visionSpendUSD += actual - reserved
        dailySpendUSD += actual - reserved
    }

    /// One turn of the live brain. The reservation stays if its usage never arrives.
    /// - Parameter picture: the part of `usd` that the picture costs. Only that part counts towards the limit on pictures.
    func reserveLive(usd: Double, picture: Double) -> String? {
        rolloverIfNeeded()
        guard usd > 0, dailySpendUSD + usd <= Double(dailyCapCents) / 100, picture <= 0 || visionSpendUSD + picture <= visionCapUSD else { return nil }
        dailySpendUSD += usd
        visionSpendUSD += max(0, picture)
        callCount += 1
        return currentDayUTC
    }

    /// Usage that no reservation covers is added in full.
    func settleLive(day: String?, reserved: Double, actual: Double) {
        rolloverIfNeeded()
        guard actual.isFinite, actual >= 0, day == nil || day == currentDayUTC else { return }
        dailySpendUSD += actual - reserved
    }

    public func snapshot() -> HostedCostSnapshot {
        rolloverIfNeeded()
        let cap = Double(dailyCapCents) / 100.0
        return HostedCostSnapshot(
            dayUTC: currentDayUTC,
            dailySpendUSD: dailySpendUSD,
            dailyCapCents: dailyCapCents,
            dailyCapUSD: cap,
            callCount: callCount,
            capReached: cap <= 0 || dailySpendUSD >= cap
        )
    }

    private func rolloverIfNeeded() {
        let today = Self.utcDayString(now())
        if today != currentDayUTC {
            currentDayUTC = today
            dailySpendUSD = 0
            visionSpendUSD = 0
            callCount = 0
        }
    }

    private static func utcDayString(_ date: Date) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let c = cal.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }
}

// MARK: - Audit logging

/// Structured local audit record for hosted decider calls, live swaps, cost-cap blocks, and
/// per-step fallbacks to local Eos. Never carries API keys or screen contents.
public struct DeciderAuditEvent: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable, Equatable {
        case backendSwapped = "backend_swapped"
        case keyValidationFailed = "key_validation_failed"
        case keyRemoved = "key_removed"
        case hostedCallSucceeded = "hosted_call_succeeded"
        case costCapReached = "cost_cap_reached"
        case fallbackToLocal = "fallback_to_local"
    }

    public var timestamp: TimeInterval
    public var kind: Kind
    public var snapshotId: String?
    public var intentEpoch: Int?
    public var requestedBackend: String
    public var actualBackend: String
    public var fellBack: Bool
    public var reason: String
    public var latencyMs: Double?
    public var dailySpendUSD: Double?
    public var dailyCapUSD: Double?

    public init(
        timestamp: TimeInterval,
        kind: Kind,
        snapshotId: String? = nil,
        intentEpoch: Int? = nil,
        requestedBackend: String,
        actualBackend: String,
        fellBack: Bool,
        reason: String,
        latencyMs: Double? = nil,
        dailySpendUSD: Double? = nil,
        dailyCapUSD: Double? = nil
    ) {
        self.timestamp = timestamp
        self.kind = kind
        self.snapshotId = snapshotId
        self.intentEpoch = intentEpoch
        self.requestedBackend = requestedBackend
        self.actualBackend = actualBackend
        self.fellBack = fellBack
        self.reason = reason
        self.latencyMs = latencyMs
        self.dailySpendUSD = dailySpendUSD
        self.dailyCapUSD = dailyCapUSD
    }
}

public protocol DeciderAuditLogging: Sendable {
    func record(_ event: DeciderAuditEvent) async
}

public actor RecordingDeciderAuditLog: DeciderAuditLogging {
    public private(set) var events: [DeciderAuditEvent] = []

    public init() {}

    public func record(_ event: DeciderAuditEvent) async {
        events.append(event)
    }
}

/// Bridges `DeciderAuditEvent` directly into SpaceWalk's persistent local `RunLog` (`events.jsonl`).
public struct RunLogDeciderAuditLogger: DeciderAuditLogging, Sendable {
    private let runLog: RunLog

    public init(runLog: RunLog) {
        self.runLog = runLog
    }

    public func record(_ event: DeciderAuditEvent) async {
        var payload: [String: JSONValue] = [
            "event": .string(event.kind.rawValue),
            "requested_backend": .string(event.requestedBackend),
            "actual_backend": .string(event.actualBackend),
            "fell_back": .bool(event.fellBack),
            "reason": .string(event.reason),
        ]
        if let sid = event.snapshotId { payload["snapshot_id"] = .string(sid) }
        if let epoch = event.intentEpoch { payload["intent_epoch"] = .number(Double(epoch)) }
        if let ms = event.latencyMs { payload["latency_ms"] = .number(ms) }
        if let spend = event.dailySpendUSD { payload["daily_spend_usd"] = .number(spend) }
        if let cap = event.dailyCapUSD { payload["daily_cap_usd"] = .number(cap) }
        runLog.log("decider_audit", payload)
    }
}

// MARK: - Swappable Decider router

/// Live-swappable `Decider` router meeting all 6 Phase 3 requirements (`research/10` §5):
/// - Defaults to local `eos-0.8b` (no hidden hosted default).
/// - Swaps on the next step with no restart.
/// - Validates hosted keys before saving to `CredentialStoring` (Keychain) or activating.
/// - Enforces a daily `HostedCostTracker` cap before outbound calls.
/// - Only callers outside the realtime loop may fall back on non-timeout errors or cap exhaustion.
public actor SwappableDecider: Decider {
    public typealias HostedFactory = @Sendable (_ apiKey: String, _ costTracker: HostedCostTracker) throws -> any Decider

    private nonisolated let selection = OSAllocatedUnfairLock(initialState: DeciderBackendID.eos)
    public nonisolated var name: String { selection.withLock { $0.displayName } }
    private nonisolated let liveCapabilities: OSAllocatedUnfairLock<DeciderCapabilities>

    /// Reflects the currently active backend's capabilities (`hosted == false` on local Eos,
    /// `hosted == true` once a hosted backend is active), so consent and masking checks stay accurate.
    public nonisolated var capabilities: DeciderCapabilities {
        liveCapabilities.withLock { $0 }
    }

    private let localDefault: any Decider
    private let hostedFactories: [DeciderBackendID: HostedFactory]
    private let keyValidators: [DeciderBackendID: any HostedKeyValidating]
    private let credentials: any CredentialStoring
    public nonisolated let costTracker: HostedCostTracker
    private let auditLog: any DeciderAuditLogging
    private let hostedTimeoutMs: Int

    public private(set) var activeBackend: DeciderBackendID = .eos
    private var activeHostedDecider: (any Decider)? = nil
    public private(set) var lastFallbackNotice: String? = nil

    public init(
        localDefault: any Decider,
        hostedFactories: [DeciderBackendID: HostedFactory] = [:],
        keyValidators: [DeciderBackendID: any HostedKeyValidating] = [:],
        credentials: any CredentialStoring,
        costTracker: HostedCostTracker = HostedCostTracker(),
        auditLog: any DeciderAuditLogging = RecordingDeciderAuditLog(),
        hostedTimeoutMs: Int = 2500
    ) {
        self.localDefault = localDefault
        self.hostedFactories = hostedFactories
        self.keyValidators = keyValidators
        self.credentials = credentials
        self.costTracker = costTracker
        self.auditLog = auditLog
        self.hostedTimeoutMs = max(50, hostedTimeoutMs)
        // Always starts local: no hidden default to a hosted model.
        self.activeBackend = .eos
        self.activeHostedDecider = nil
        self.liveCapabilities = OSAllocatedUnfairLock(initialState: localDefault.capabilities)
    }

    /// Validates a candidate key with the selected hosted provider without saving or activating.
    public func testKey(_ key: String, for backend: DeciderBackendID) async -> Bool {
        guard backend.isHosted else { return false }
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let validator = keyValidators[backend] else { return false }
        return await validator.validate(apiKey: trimmed)
    }

    /// Switches back to the local default (`eos-0.8b`) for the next step, no restart.
    /// Preserves every saved Keychain key (human decision SWL-21); use `removeKey(_:)` to delete one.
    public func useLocal() async {
        let prev = activeBackend
        selection.withLock { $0 = .eos }
        activeBackend = .eos
        activeHostedDecider = nil
        let localCaps = localDefault.capabilities
        liveCapabilities.withLock { $0 = localCaps }
        lastFallbackNotice = nil
        await auditLog.record(
            DeciderAuditEvent(
                timestamp: Mono.now(),
                kind: .backendSwapped,
                requestedBackend: DeciderBackendID.eos.rawValue,
                actualBackend: DeciderBackendID.eos.rawValue,
                fellBack: false,
                reason: "switched from \(prev.rawValue) to local \(localDefault.name)"
            )
        )
    }

    /// Deletes only `backend`'s saved credential from Keychain and records the removal in the
    /// audit log (without the key). Refuses while `backend` is active — callers switch to Eos
    /// via `useLocal()` first (matching `DecisionSettings` PR #33 / SWL-21).
    public func removeKey(_ backend: DeciderBackendID) async -> Bool {
        guard backend.isHosted else { return false }
        guard activeBackend != backend else { return false }
        do {
            try await credentials.delete(for: backend)
        } catch {
            return false
        }
        await auditLog.record(
            DeciderAuditEvent(
                timestamp: Mono.now(),
                kind: .keyRemoved,
                requestedBackend: backend.rawValue,
                actualBackend: activeBackend.rawValue,
                fellBack: false,
                reason: "removed saved key for \(backend.rawValue)"
            )
        )
        return true
    }

    /// Activates a hosted backend (`jev` or `gpt-6-luna`) for the next step with no restart.
    ///
    /// - When `newKey` is provided, validates it with the provider BEFORE saving to Keychain or
    ///   changing the active backend. On failure, preserves the previous selection and writes nothing.
    /// - When `newKey` is nil, reuses the saved Keychain key for `backend`.
    public func switchToHosted(
        _ backend: DeciderBackendID,
        newKey: String? = nil,
        dailyCapCents: Int? = nil
    ) async -> Bool {
        guard backend.isHosted, let factory = hostedFactories[backend] else { return false }
        if let cap = dailyCapCents, cap <= 0 { return false }

        let resolvedKey: String
        if let raw = newKey {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let validator = keyValidators[backend] else {
                await auditLog.record(
                    DeciderAuditEvent(
                        timestamp: Mono.now(),
                        kind: .keyValidationFailed,
                        requestedBackend: backend.rawValue,
                        actualBackend: activeBackend.rawValue,
                        fellBack: false,
                        reason: "key missing or no validator registered"
                    )
                )
                return false
            }
            let valid = await validator.validate(apiKey: trimmed)
            guard valid else {
                await auditLog.record(
                    DeciderAuditEvent(
                        timestamp: Mono.now(),
                        kind: .keyValidationFailed,
                        requestedBackend: backend.rawValue,
                        actualBackend: activeBackend.rawValue,
                        fellBack: false,
                        reason: "provider rejected key; previous backend preserved"
                    )
                )
                return false
            }
            do {
                try await credentials.save(key: trimmed, for: backend)
            } catch {
                await auditLog.record(
                    DeciderAuditEvent(
                        timestamp: Mono.now(),
                        kind: .keyValidationFailed,
                        requestedBackend: backend.rawValue,
                        actualBackend: activeBackend.rawValue,
                        fellBack: false,
                        reason: "failed to store key in Keychain"
                    )
                )
                return false
            }
            resolvedKey = trimmed
        } else {
            guard let saved = try? await credentials.load(for: backend), !saved.isEmpty else {
                return false
            }
            resolvedKey = saved
        }

        let built: any Decider
        do {
            built = try factory(resolvedKey, costTracker)
        } catch {
            return false
        }

        if let cap = dailyCapCents {
            await costTracker.setDailyCapCents(cap)
        }
        let prev = activeBackend
        selection.withLock { $0 = backend }
        activeBackend = backend
        activeHostedDecider = built
        let hostedCaps = built.capabilities
        liveCapabilities.withLock { $0 = hostedCaps }
        lastFallbackNotice = nil
        let snap = await costTracker.snapshot()
        await auditLog.record(
            DeciderAuditEvent(
                timestamp: Mono.now(),
                kind: .backendSwapped,
                requestedBackend: backend.rawValue,
                actualBackend: backend.rawValue,
                fellBack: false,
                reason: "switched from \(prev.rawValue) to hosted \(backend.rawValue)",
                dailySpendUSD: snap.dailySpendUSD,
                dailyCapUSD: snap.dailyCapUSD
            )
        )
        return true
    }

    public func decide(_ batch: DecisionBatch) async throws -> StepDecisions {
        if Task.isCancelled { throw DeciderError.cancelled }

        guard activeBackend.isHosted, let hosted = activeHostedDecider else {
            guard HostedStep.current == nil else { throw DeciderError.cancelled }
            return try await localDefault.decide(batch)
        }

        let requested = activeBackend
        guard !HostedStep.localStep else { throw DeciderError.cancelled }
        let realtime = HostedStep.current != nil
        guard let reservation = await costTracker.reserve(requested) else {
            let snap = await costTracker.snapshot()
            await auditLog.record(
                DeciderAuditEvent(
                    timestamp: Mono.now(),
                    kind: .costCapReached,
                    snapshotId: batch.snapshotId,
                    intentEpoch: batch.intentEpoch,
                    requestedBackend: requested.rawValue,
                    actualBackend: realtime ? requested.rawValue : localDefault.name,
                    fellBack: !realtime,
                    reason: "daily hosted cost cap ($\(String(format: "%.2f", snap.dailyCapUSD))) reached",
                    dailySpendUSD: snap.dailySpendUSD,
                    dailyCapUSD: snap.dailyCapUSD
                )
            )
            if realtime { throw DeciderError.unavailable("Daily hosted cost cap reached") }
            return try await runLocalFallback(
                batch: batch,
                requested: requested,
                reason: "daily hosted cost cap reached"
            )
        }

        let timeoutMs = realtime ? HostedStep.timeoutMs : min(hostedTimeoutMs, 900)
        do {
            let step = try await Self.runWithTimeout(timeoutMs: timeoutMs) {
                try await HostedCostTracker.$reservation.withValue(reservation) {
                    try Task.checkCancellation()
                    return try await hosted.decide(batch)
                }
            }
            guard step.isConsistent(with: batch) else {
                throw DeciderError.malformed("hosted answer failed DecisionBatch consistency check")
            }
            lastFallbackNotice = nil
            let snap = await costTracker.snapshot()
            await auditLog.record(
                DeciderAuditEvent(
                    timestamp: Mono.now(),
                    kind: .hostedCallSucceeded,
                    snapshotId: batch.snapshotId,
                    intentEpoch: batch.intentEpoch,
                    requestedBackend: requested.rawValue,
                    actualBackend: step.backend,
                    fellBack: false,
                    reason: "ok",
                    latencyMs: step.latencyMs,
                    dailySpendUSD: snap.dailySpendUSD,
                    dailyCapUSD: snap.dailyCapUSD
                )
            )
            return step
        } catch DeciderError.cancelled {
            throw DeciderError.cancelled
        } catch is CancellationError {
            throw DeciderError.cancelled
        } catch let err as DeciderError {
            if case .timedOut = err { throw err }
            if realtime || Task.isCancelled { throw err }
            return try await runLocalFallback(
                batch: batch,
                requested: requested,
                reason: Self.describe(err)
            )
        } catch {
            if realtime || Task.isCancelled { throw error }
            return try await runLocalFallback(
                batch: batch,
                requested: requested,
                reason: "hosted error: \(type(of: error))"
            )
        }
    }

    // MARK: Internal

    private func runLocalFallback(
        batch: DecisionBatch,
        requested: DeciderBackendID,
        reason: String
    ) async throws -> StepDecisions {
        let localStep = try await localDefault.decide(batch)
        lastFallbackNotice = "\(requested.displayName) failed (\(reason)); \(localDefault.name) took this step."
        let snap = await costTracker.snapshot()
        await auditLog.record(
            DeciderAuditEvent(
                timestamp: Mono.now(),
                kind: .fallbackToLocal,
                snapshotId: batch.snapshotId,
                intentEpoch: batch.intentEpoch,
                requestedBackend: requested.rawValue,
                actualBackend: localStep.backend,
                fellBack: true,
                reason: reason,
                latencyMs: localStep.latencyMs,
                dailySpendUSD: snap.dailySpendUSD,
                dailyCapUSD: snap.dailyCapUSD
            )
        )
        return localStep
    }

    private static func describe(_ error: DeciderError) -> String {
        switch error {
        case .unavailable(let m): "unavailable: \(m)"
        case .timedOut(let ms): "timed out after \(ms) ms"
        case .malformed(let m): "malformed: \(m)"
        case .cancelled: "cancelled"
        }
    }

    private static func runWithTimeout(
        timeoutMs: Int,
        operation: @escaping @Sendable () async throws -> StepDecisions
    ) async throws -> StepDecisions {
        try await withThrowingTaskGroup(of: StepDecisions.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: .milliseconds(max(1, timeoutMs)))
                throw DeciderError.timedOut(afterMs: timeoutMs)
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else {
                throw DeciderError.cancelled
            }
            return first
        }
    }
}
