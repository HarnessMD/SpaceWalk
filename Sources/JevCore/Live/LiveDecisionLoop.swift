import Foundation

/// When the first clause of words that are still coming in may run before the user has finished.
///
/// Only a complete leading clause qualifies: another clause has begun after it ("open Chrome and google…"). Only the
/// picker's answer counts, at 0.9 or more, for opening or switching to one installed app or opening a new browser tab.
/// Everything else waits for the final words. The clause is the user's own words, never text read from the screen.
public enum EarlyStart {
    /// The only workflows that may start early: each is undone by the user's next words at no cost.
    public static let workflows: Set<String> = ["app.open", "app.switch", "web.new"]
    public static let confidence = 0.9

    /// The first clause and what follows it, when the words already hold a second clause. Nil while there is only one.
    public static func leadingClause(_ text: String) -> (clause: String, rest: String)? {
        guard RequestGuard.inspect(text) == .proceed, !RequestGuard.ambiguousAction(text) else { return nil }
        let clauses = Questions.goalClauses(text, preservingPIM: true)
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " ,.;")) }
        guard clauses.count >= 2, let first = clauses.first, first.split(separator: " ").count >= 2 else { return nil }
        let rest = clauses.dropFirst().filter { !$0.isEmpty }.joined(separator: " then ")
        return rest.isEmpty ? nil : (first, rest)
    }

    public enum Verdict: Sendable, Equatable {
        /// Start this workflow now. `app` is the bundle id the step brings to the front, when it names one.
        case start(id: String, app: String?, confidence: Double)
        /// Wait for the final words. A token of ours.
        case wait(String)

        public var token: String {
            switch self {
            case .start(let id, _, _): "start:" + id
            case .wait(let why): why
            }
        }
    }

    /// - Parameter keysHeld: the talk keys are down. A new tab is a keystroke, which held modifiers would change.
    public static func judge(_ clause: String, picker: any CommandPicker, apps: [Config.AppEntry], keysHeld: Bool) -> Verdict {
        guard RequestGuard.inspect(clause) == .proceed, !RequestGuard.ambiguousAction(clause) else { return .wait("guarded") }
        guard let r = try? picker.pick(clause) else { return .wait("picker_unavailable") }
        guard r.routeHead == nil || r.routeHead == .easy else { return .wait("route") }
        guard r.multi <= PickerPolicy.multiThreshold else { return .wait("multi") }
        guard r.confidence >= confidence, r.confidence > r.noneProbability else { return .wait("low_confidence") }
        guard workflows.contains(r.bestId) else { return .wait("not_early") }
        let decision = PickerPolicy.decide(r, schema: picker.schema, catalog: .shared, resolver: SlotResolver(apps: apps), threshold: confidence)
        guard case .workflow(let step) = decision, step.id == r.bestId else { return .wait("slots") }
        if step.id == "web.new" { return keysHeld ? .wait("keys_held") : .start(id: step.id, app: nil, confidence: r.confidence) }
        // One installed app, named in full in the words as said (never a near match for a misheard name), that is not
        // blocked, a shell or a system app: the same rule hands-free uses.
        guard step.slots["app"] != nil, let said = r.slots["app"],
              case .openApp(let bundleId, _)? = SpokenCommand.earlyAction("open " + said, apps: apps) else {
            return .wait("app_unclear")
        }
        return .start(id: step.id, app: bundleId, confidence: r.confidence)
    }

    static func same(_ a: String, _ b: String) -> Bool { Transcript.normalize(a, maxChars: .max) == Transcript.normalize(b, maxChars: .max) }
}

/// The live decision loop: it wakes on final words, on a confident leading clause of words still coming in, on a change
/// of screen and on a step that is done, and reads everything else from the `ContextStore`, never waiting on a source.
///
/// Final words go on as one request, as they always did. With an early start (`EarlyStart`), the leading clause has
/// already gone; the rest goes once that step shows on the screen (its app is in front) or has ended. Words that were
/// revised so that the clause no longer leads go whole. Nothing here asks the user anything; a failure is the request's
/// own one "Failed:" line.
public actor LiveDecisionLoop {
    public struct Request: Sendable, Equatable {
        /// The user's words, or part of them. Never the screen's text.
        public var words: String
        /// The leading clause, started before the words were final.
        public var early: Bool
    }
    /// Runs one request to its end. The loop binds the request's `RequestTimeline` around it.
    public typealias Dispatch = @Sendable (Request) async -> Void

    private struct Early {
        var clause: String
        var id: String
        var app: String?
        var decidedAt: Double
        var timeline: RequestTimeline
        var done = false
        var finalized = false
    }

    private let store: ContextStore
    private let picker: (any CommandPicker)?
    private let apps: [Config.AppEntry]
    private let log: RunLog?
    private let dispatch: Dispatch
    private let keysHeld: @Sendable () -> Bool
    private let mayStart: @Sendable () async -> Bool
    /// The longest the rest of the words wait for the early step.
    private let earlyWaitS: Double
    private var early: Early?
    private var judged: String?
    /// The leading clause as the last partial words read it: a clause starts early only once two updates in a row agree,
    /// so words the recognizer is still revising ("open notes" becoming "open notion") never start anything.
    private var steady: String?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var listener: Task<Void, Never>?

    /// - Parameters:
    ///   - picker: the trained picker. Nil (no model on this Mac): nothing starts early, and final words go on as before.
    ///   - keysHeld: whether the talk keys are down now.
    ///   - mayStart: asked before an early start; false while the words need SpaceWalk's name first (after a stop).
    public init(store: ContextStore, picker: (any CommandPicker)?, apps: [Config.AppEntry] = [], log: RunLog? = nil,
                earlyWaitS: Double = 4, keysHeld: @escaping @Sendable () -> Bool = { false },
                mayStart: @escaping @Sendable () async -> Bool = { true }, dispatch: @escaping Dispatch) {
        self.store = store; self.picker = picker; self.apps = apps; self.log = log; self.earlyWaitS = earlyWaitS
        self.keysHeld = keysHeld; self.mayStart = mayStart; self.dispatch = dispatch
    }

    /// Wakes on every change the store hears.
    public func start() {
        guard listener == nil else { return }
        let events = store.events()
        listener = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                await self.wake(event)
            }
        }
    }

    public func stop() {
        listener?.cancel(); listener = nil
        wakeWaiters()
    }

    /// A new utterance: the talk key went down. An early step still running keeps running.
    public func begin() {
        early = nil; judged = nil; steady = nil
        store.write(words: "", isFinal: false)
        wakeWaiters()
    }

    /// The words are final: from the released talk key, or a phrase heard hands-free. Call it where the request's
    /// `RequestTimeline` and `SpeechTiming` are bound; the request that goes on inherits them.
    public nonisolated func final(_ text: String) {
        store.write(words: text, isFinal: true)
        Task { await self.finish(text) }
    }

    private func wake(_ event: LiveEvent) async {
        switch event {
        case .words(final: false):
            if let words = store.snapshot().words, !words.isFinal { await partial(words.text) }
        case .words(final: true): break
        case .screen(.tree):
            checkEarlyShown()
            if let seen = ModelScreen.visible(store.snapshot()) { picker?.prepareClicks(seen.elements) }
        case .screen, .step: checkEarlyShown()
        }
    }

    // MARK: early start

    private func partial(_ text: String) async {
        if let e = early, e.finalized || Mono.now() - e.decidedAt > 10 { early = nil }
        guard early == nil, let picker, let clause = EarlyStart.leadingClause(text)?.clause, judged != clause else { return }
        guard let last = steady, EarlyStart.same(last, clause) else { steady = clause; return }
        judged = clause
        let now = Mono.now()
        let verdict = EarlyStart.judge(clause, picker: picker, apps: apps, keysHeld: keysHeld())
        let snap = store.snapshot()
        var fields: [String: JSONValue] = ["verdict": .string(verdict.token), "ms": .number(((Mono.now() - now) * 10000).rounded() / 10)]
        for source in LiveSource.allCases { fields["fresh_\(source.rawValue)_ms"] = snap.ageMs(source, now: now).map { .number($0.rounded()) } ?? .null }
        guard case .start(let id, let app, _) = verdict, await mayStart(), early == nil, judged == clause else {
            log?.log("live_early", fields)
            return
        }
        fields["started"] = .bool(true)
        log?.log("live_early", fields)
        let timeline = RequestTimeline(origin: now, source: .early)
        timeline.context = store
        early = Early(clause: clause, id: id, app: app, decidedAt: now, timeline: timeline)
        Task { [dispatch] in
            await RequestTimeline.$current.withValue(timeline) {
                await SpeechTiming.$current.withValue(nil) { await dispatch(Request(words: clause, early: true)) }
            }
            self.earlyEnded(timeline)
        }
        checkEarlyShown()
    }

    private func earlyEnded(_ timeline: RequestTimeline) {
        guard early?.timeline === timeline else { return }
        early?.done = true
        wakeWaiters()
    }

    /// The early step's app is in front: the step shows on the screen, so the rest of the words may go.
    private func checkEarlyShown() {
        guard let e = early, !e.done, let app = e.app, let front = store.snapshot().front,
              front.app.bundleId.caseInsensitiveCompare(app) == .orderedSame, (store.snapshot().at[.front] ?? 0) > e.decidedAt else { return }
        early?.done = true
        wakeWaiters()
    }

    private func wakeWaiters() {
        let w = waiters; waiters = []
        for c in w { c.resume() }
    }

    private func waitForEarly() async {
        let until = Mono.now() + earlyWaitS
        let deadline = Task { [weak self, earlyWaitS] in
            // A little past `until`, so the loop below sees it has passed.
            try? await Task.sleep(for: .seconds(earlyWaitS + 0.02))
            await self?.wakeWaiters()
        }
        defer { deadline.cancel() }
        while let e = early, !e.done, !Task.isCancelled, Mono.now() < until {
            await withCheckedContinuation { waiters.append($0) }
        }
    }

    // MARK: final words

    private func finish(_ text: String) async {
        let timeline = RequestTimeline.current
        timeline?.context = store
        defer { early = nil; judged = nil; steady = nil }
        guard var e = early else {
            // "early" records a leading clause, independent of the single-command endpoint.
            log?.log("live_final", ["early": .bool(false), "short_endpoint": .bool(SpeechTiming.current?.shortEndpoint == true)])
            return await dispatch(Request(words: text, early: false))
        }
        e.finalized = true; early = e
        // The rest, when the clause still leads; nil when the words were revised and no longer start with it.
        let rest: String?
        if let lead = EarlyStart.leadingClause(text), EarlyStart.same(lead.clause, e.clause) { rest = lead.rest }
        else if EarlyStart.same(text, e.clause) { rest = "" }
        else { rest = nil }
        let started = Mono.now()
        await waitForEarly()
        let actionAt = e.timeline.time(.action)
        timeline?.noteEarly(id: e.id, decidedAt: e.decidedAt, actionAt: actionAt)
        let origin = timeline?.origin ?? started
        func rel(_ t: Double?) -> JSONValue { t.map { .number((($0 - origin) * 1000).rounded()) } ?? .null }
        log?.log("live_final", ["early": .bool(true), "id": .string(e.id), "rest": .string(rest == nil ? "revised" : rest!.isEmpty ? "none" : "sent"),
                                "early_decided_ms": rel(e.decidedAt), "early_action_ms": rel(actionAt),
                                "waited_ms": .number(((Mono.now() - started) * 1000).rounded())])
        switch rest {
        case .some(let words) where words.isEmpty: return
        case .some(let words): await dispatch(Request(words: words, early: false))
        case .none: await dispatch(Request(words: text, early: false))
        }
    }
}
