import Foundation
import Synchronization

/// One request's clock: when each stage began, which tier decided, and which guard ended it.
/// It rides with the request's task, so the loop, the transport and the runner all mark the same one.
/// It holds times and tokens of ours only, never the user's words or anything read from the screen.
public final class RequestTimeline: Sendable {
    @TaskLocal public static var current: RequestTimeline?

    /// The first of each is kept. The raw value is the field in the `timeline` event, in ms from `origin`.
    public enum Mark: String, Sendable, CaseIterable {
        case speechFinal = "speech_final_ms"
        case walkStart = "walk_start_ms", walkEnd = "walk_end_ms"
        case decisionStart = "decision_start_ms", firstByte = "decision_first_byte_ms", decisionEnd = "decision_end_ms"
        case action = "first_action_ms", change = "first_change_ms"
    }
    /// How the request came in: a released talk key, a phrase heard hands-free, or the panel.
    public enum Source: String, Sendable { case hold, handsFree = "hands_free", typed }

    private struct State {
        var marks: [Mark: Double] = [:]
        var tier: String?, why: String?, changeBy: String?
        var decisions = 0, steps = 0
        var taken = false
        /// A plan's steps, one entry per attempt: `{id, tier, attempt, result, ms}`. Ids and tokens of ours.
        var plan: [JSONValue] = []
        /// The on-device models' own time: `picker`, `local_planner`.
        var models: [String: Double] = [:]
    }
    private let state = Mutex(State())
    /// What every time is counted from: the talk key coming up, the last sound hands-free, or the panel's submit.
    public let origin: Double
    public let source: Source

    public init(origin: Double, source: Source) { self.origin = origin; self.source = source }

    /// One timeline is one request. False when a request has it already: a task started inside it inherited it.
    func take() -> Bool {
        state.withLock { s in
            guard !s.taken else { return false }
            s.taken = true
            return true
        }
    }

    public func mark(_ mark: Mark, at: Double = Mono.now()) {
        state.withLock { s in
            guard s.marks[mark] == nil else { return }
            // Only the decision's own call counts: a locator's call is no first byte of a decision.
            if mark == .firstByte, s.marks[.decisionStart] == nil || s.marks[.decisionEnd] != nil { return }
            s.marks[mark] = at
        }
    }

    /// Who answered. The first decision's tier is the request's: `local_shortcut`, `local_decider:<name>` or `hosted:<model id>`.
    func decided(tier: String) { state.withLock { $0.decisions += 1; $0.tier = $0.tier ?? tier } }
    func stepRan() { state.withLock { $0.steps += 1 } }
    /// An on-device model's time for this request, as `<name>_ms`. The first is kept.
    func model(_ name: String, ms: Double) { state.withLock { if $0.models[name] == nil { $0.models[name] = ms } } }

    /// One attempt at a plan's step: its catalog id, who ran it (`workflow`, `local_route` or `free`), the attempt, how
    /// it went (`verified`, `missed:<why>`, `stopped`) and how long it took. Never its slots: those are the user's words.
    func planStep(id: String, tier: String, attempt: Int, result: String, ms: Double) {
        state.withLock {
            $0.plan.append(.object(["id": .string(id), "tier": .string(tier), "attempt": .number(Double(attempt)),
                                    "result": .string(result), "ms": .number(ms.rounded())]))
        }
    }

    /// The screen answered the first step: the executor verified it (`verify`), or the look after it differed (`screen`).
    func changed(by how: String, at: Double) {
        mark(.change, at: at)
        state.withLock { $0.changeBy = $0.changeBy ?? how }
    }

    /// The guard that is ending the request, as `name` or `name:value`. The first one is kept: it is the closest to the cause.
    public func note(why: String) { state.withLock { $0.why = $0.why ?? why } }
    public var why: String? { state.withLock { $0.why } }
    /// The guard that ends a plan: it says more than the miss that led to it.
    func renote(why: String) { state.withLock { $0.why = why } }
    /// The guard a plan's step noted, cleared for the step's next attempt: a miss the plan recovers from is not why it ended.
    func takeWhy() -> String? { state.withLock { s in defer { s.why = nil }; return s.why } }

    /// The fields of the `timeline` event. `end` is `request_end`'s token.
    func fields(end: String, why: String?, dryRun: Bool, at: Double = Mono.now()) -> [String: JSONValue] {
        let s = state.withLock { $0 }
        func ms(_ t: Double) -> JSONValue { .number(((t - origin) * 1000).rounded()) }
        var out: [String: JSONValue] = [
            "source": .string(source.rawValue), "t0": .number(origin), "key_release_ms": source == .hold ? .number(0) : .null,
            "request_end_ms": ms(at), "tier": s.tier.map(JSONValue.string) ?? .null, "end": .string(end), "why": why.map(JSONValue.string) ?? .null,
            "change_by": s.changeBy.map(JSONValue.string) ?? .null, "decisions": .number(Double(s.decisions)), "steps": .number(Double(s.steps)), "dry_run": .bool(dryRun),
        ]
        for mark in Mark.allCases { out[mark.rawValue] = s.marks[mark].map(ms) ?? .null }
        if !s.plan.isEmpty { out["plan"] = .array(s.plan) }
        for (name, ms) in s.models { out[name + "_ms"] = .number((ms * 10).rounded() / 10) }
        if source == .hold, let ack = Self.ack.withLock({ $0 }), abs(ack.keyUp - origin) < 1 { out["heard_ms"] = .number(ack.ms.rounded()) }
        return out
    }

    // MARK: The notch's answer to the key coming up

    private static let ack = Mutex<(keyUp: Double, ms: Double)?>(nil)
    /// The notch showed that it heard, `ms` after the talk key came up at `keyUp`.
    public static func heard(keyUp: Double, ms: Double) { ack.withLock { $0 = (keyUp, ms) } }
}

extension Observation {
    /// Why this screen stays on the Mac: a private window, a blocked app or a password field. Nil when it may be sent.
    var protectedFlag: String? {
        if blackedOut { return "blackout" }
        if Config.denyApps.contains(app.bundleId) { return "blocked_app" }
        if focusedField?.secure == true { return "secure_field" }
        return nil
    }
}
