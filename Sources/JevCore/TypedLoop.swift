import Foundation

/// Runs one typed request: look at the screen, build the actions, let the decider pick one, run it,
/// look again, until it is done or cannot go on. It acts through `run` only, which must be the gated
/// runner: this loop asks nothing and allows nothing by itself.
public actor TypedLoop {
    /// One picked action, for the gated runner.
    public struct Pick: Sendable {
        public var candidate: Candidate
        /// Where its text stands in the user's words.
        public var span: Range<Int>?
        /// The model's view, which can only make the gate stricter.
        public var riskHigh: Bool
        /// The decider's own probability for this step is below `confidenceFloor`: the gate refuses it.
        public var unsure: Bool
        public var observation: Observation
        /// The runner's mark from before the decision.
        public var mark: Int
        /// What set this decision off, and when it was seen.
        public var trigger = Trigger(kind: .request, at: Mono.now())
        /// When the step before this one ended. nil for the first.
        public var lastStepEnded: Double?
    }
    public struct Trigger: Sendable {
        /// The request itself, a change on the screen, or another look at a screen that had not changed.
        public enum Kind: String, Sendable { case request, screen, look }
        public var kind: Kind
        /// On the `Mono` clock.
        public var at: Double
    }
    public typealias Run = @Sendable (Pick) async -> ExecutionOutcome

    public enum End: Sendable, Equatable {
        case done
        /// The site the words ask for is already in front, before any step ran.
        case alreadyOpen
        case closeUnavailable(String)
        /// The decider calls it done, but nothing on the screen changed.
        case unchanged
        case notForMe
        /// The target is not in the element list; needs the vision fallback.
        case needsVision
        /// The same action again on the same screen, or nothing to do after several looks.
        case stuck
        /// The decider picked something this request has already done, whatever else on the screen has changed.
        case repeated
        /// The decider failed, or answered with something that was not on offer.
        case undecided
        /// The task's app could not be read: it has quit, or the perception cannot see it behind another.
        case unreadable(app: String)
        /// The app in front is on the blocked-apps list and the words ask for nothing outside it.
        case blocked(app: String)
        /// A step was refused, declined or failed. One sentence for the panel.
        case failed(String)
        case tooManySteps, tooSlow
        /// A newer request, a stop or a takeover came in between.
        case cancelled
        /// A dry run went as far as it can. The steps it showed, in a person's words.
        case shown([String])
    }

    public struct Limits: Sendable {
        public var steps = 12, waits = 3
        /// The most time the screen gets to react after an action, and the time between looks while waiting.
        public var settleMs = 300, waitMs = 500
        /// Looks at a page or app that was just opened and shows nothing yet, `waitMs` apart.
        public var emptyLooks = 6
        /// The wait after an action ends early once the screen has changed and then stayed the same for
        /// `quietMs`, checked every `checkMs`.
        public var checkMs = 50, quietMs = 100
        public init() {}
    }

    /// Below this the step is more likely wrong than right. Clicks nobody asked for ran at 0.33 to 0.46.
    public static let confidenceFloor = 0.5

    private let perception: any Perceiving
    private let decider: any Decider
    private let limits: Limits
    private let apps: [Config.AppEntry]
    private let customInstructions: String
    private let mark: @Sendable () async -> Int
    private let app: @Sendable () async -> AppIdentity?
    private let run: Run
    private let dryRun: @Sendable () -> Bool
    private let log: RunLog?
    private let notice: @Sendable (String) -> Void
    private var pending: Task<StepDecisions, Error>?
    private var epoch = 0
    private var shown: [(action: Action, words: String)] = []
    /// The user's words of the latest request, for `resume`.
    private var words: String?
    /// One that was replaced can still be waiting for its decider.
    private var running = 0
    /// What the request has done so far. Compared without the screen: an app whose screen
    /// changes all the time got the same text ten times, because no two looks were ever the same.
    private var acted: Set<String> = []
    /// Which of the user's words have been typed. The same words are never typed twice, in any field: a
    /// field's own label can change once it holds text.
    private var typed: [Range<Int>] = []

    /// - Parameters:
    ///   - app: the app the task is pinned to, asked before every look. nil means the one in front.
    ///   - apps: the apps installed on this Mac, so the user can open one that is not in `Config.apps`.
    ///   - dryRun: asked once, when a request starts. `run` shows steps and does nothing, so the screen never answers. Each action is shown
    ///     once, and the request ends with the list instead of `done` or `unchanged`.
    public init(perception: any Perceiving, decider: any Decider, customInstructions: String = "", limits: Limits = Limits(), apps: [Config.AppEntry] = [], dryRun: @autoclosure @escaping @Sendable () -> Bool = false,
                log: RunLog? = nil, notice: @escaping @Sendable (String) -> Void = { _ in },
                mark: @escaping @Sendable () async -> Int = { 0 }, app: @escaping @Sendable () async -> AppIdentity? = { nil }, run: @escaping Run) {
        self.log = log; self.notice = notice
        self.perception = perception; self.decider = decider; self.customInstructions = customInstructions; self.limits = limits; self.apps = apps; self.mark = mark; self.app = app; self.run = run; self.dryRun = dryRun
    }

    /// Ends the request that is running. Its step in flight is the runner's to stop.
    public func stop() async {
        pending?.cancel()
        epoch += 1
        await perception.readText(false)
    }

    /// How long a step waits for text that is still being read.
    static let textWaitS = 1.5

    private func isCurrent(_ mine: Int, _ before: Int) async -> Bool { await mark() == before && mine == epoch }

    /// The same request again, from a fresh look at the screen. Nothing happens if there was none.
    public func resume(input: Double = Mono.now()) async -> End {
        guard let words else { return .cancelled }
        return await start(words, input: input)
    }

    /// `raw` is the user's own words, never screen text. Replaces a request that is still running.
    public func start(_ raw: String, input: Double = Mono.now()) async -> End {
        pending?.cancel()
        epoch += 1
        acted = []; typed = []
        words = raw
        shown = []
        let mine = epoch, dry = dryRun()
        running += 1
        let requestMark = await mark()
        await perception.readText(true)
        let end = await go(raw, mine, dry, input, requestMark)
        running -= 1
        if running == 0 { await perception.readText(false) }
        guard dry, mine == epoch, end != .tooSlow, !shown.isEmpty else { return end }
        switch end {
        case .cancelled, .failed, .unreadable: return end
        default: return .shown(shown.map(\.words))
        }
    }

    private func go(_ raw: String, _ mine: Int, _ dryRun: Bool, _ input: Double, _ mark: Int) async -> End {
        let spans = Spans.extract(from: raw), now = Mono.now(), id = Ident.make("u")
        let utterance = Utterance(id: id, physicalId: id, revision: 1, rawText: raw, isFinal: true, startedAt: now, updatedAt: now, intentEpoch: mine)
        var last: (action: Action, outcome: ExecutionOutcome, before: Observation, words: String)?
        var shortcut: [SiteShortcuts.Step]?
        var changed = false, steps = 0, waits = 0, emptyLooks = 0, waitedForText = false
        var trigger = Trigger(kind: .request, at: now), previous: Observation?, noticed: Double?, ended: Double?

        var since = input, misses = 0
        func retry(_ model: String) -> Bool {
            misses += 1
            guard misses < 2 else { return false }
            notice("Still waiting for " + model)
            since = Mono.now()
            return true
        }
        while true {
            let attempt = decider.capabilities.hosted ? HostedStep(input: since) : nil
            let model = decider.name
            guard await isCurrent(mine, mark) else { return .cancelled }
            let front = await app()
            if previous == nil { await perception.prepareFirstLook(app: front) }
            else { await perception.invalidate() }
            let seen = await perception.observe(app: front)
            guard mine == epoch else { return .cancelled }
            // An empty look is never put to the decider.
            if seen.unavailable { return await isCurrent(mine, mark) ? .unreadable(app: seen.app.name) : .cancelled }
            if let noticed { trigger = Trigger(kind: .screen, at: noticed) }
            else if let previous { trigger = Trigger(kind: previous.sameScreen(as: seen) ? .look : .screen, at: seen.takenAt) }
            previous = seen; noticed = nil
            if let last, !last.before.sameScreen(as: seen) || last.outcome.verification.outcome == .verified { changed = true }
            // A verified no-op (for example, scrolling at the end) still needs the usual decision.
            if !dryRun, steps == 1, let last, last.outcome.result.status == .acknowledged,
               last.outcome.verification.outcome == .verified, !last.before.sameScreen(as: seen),
               Self.coversRequest(raw, action: last.action, on: last.before) {
                return await isCurrent(mine, mark) ? .done : .cancelled
            }
            // A page that is still loading has nothing to choose from, and the decider gave up on it.
            if !dryRun, let last, last.action.leavesTheScreen, seen.elements.isEmpty, !seen.unreadable, emptyLooks < limits.emptyLooks {
                emptyLooks += 1
                try? await Task.sleep(for: .milliseconds(limits.waitMs))
                guard await isCurrent(mine, mark) else { return .cancelled }
                continue
            }

            if steps == 0, waits == 0, decider is EverydayDecider {
                shortcut = SiteShortcuts.plan(raw, host: seen.pageHost)
            }
            if let plan = shortcut, case .target(.videos)? = plan.first,
               seen.pageHost == "youtube.com", seen.elements.contains(where: { $0.text == "Popular" && ["radio", "button"].contains($0.role) }) {
                shortcut?.removeFirst()
            }
            let candidates: [Candidate]
            if let next = shortcut?.first {
                candidates = await next.candidate(on: seen, using: perception).map { [$0] } ?? []
            } else {
                candidates = StepCandidates.build(from: seen, words: raw, spans: spans, apps: apps)
            }
            var batch = DecisionBatch(snapshotId: seen.snapshotId, intentEpoch: mine, utterance: utterance, customInstructions: customInstructions, observation: seen,
                                      candidates: candidates, spans: spans,
                                      lastResult: last?.outcome.result, lastStep: last?.words, lastVerification: last?.outcome.verification)
            if seen.localOnly {
                guard last == nil else { return changed ? .done : .unchanged }
                guard let pick = StepCandidates.localInput(raw, on: seen, spans: spans, candidates: batch.candidates) else { return .stuck }
                let span = pick.payload.flatMap { spans.payload(text: $0)?.range }
                if let speech = SpeechTiming.current, !(await speech.waitIfNeeded(for: pick)) { return .cancelled }
                guard await isCurrent(mine, mark) else { return .cancelled }
                let outcome = await run(Pick(candidate: pick, span: span, riskHigh: false, unsure: false, observation: seen,
                                             mark: mark, trigger: trigger, lastStepEnded: ended))
                if outcome.result.status == .failed { return .failed(outcome.result.detail) }
                return dryRun ? .shown([pick.plainWords]) : .done
            }
            if batch.candidates.isEmpty, let target = StepCandidates.closeTarget(raw, apps: apps, screen: seen) {
                guard await isCurrent(mine, mark) else { return .cancelled }
                switch target {
                case .unavailable(let reason): return .closeUnavailable(reason)
                case .app(let app):
                    // Protected targets are never offered. Ask the gate for its refusal locally.
                    let candidate = StepCandidates.quitCandidate(app, on: seen)
                    let request = GateRequest(action: .delegate(candidate), app: seen.app)
                    if case .deny(let reason) = LockedListGate.judge(request) { return .closeUnavailable(reason) }
                    return .stuck
                }
            }
            // Nothing to offer inside a blocked app. Asked anyway, the decider called it done.
            if last == nil, seen.unreadable, batch.candidates.isEmpty { return await isCurrent(mine, mark) ? .blocked(app: seen.app.name) : .cancelled }
            // Taken while the decider thinks, so it costs the step nothing.
            async let before = limits.settleMs > 0 ? perception.fingerprint(app: front) : nil
            let answer: StepDecisions
            guard SpeechTiming.current?.cancelled != true else { return .cancelled }
            defer { attempt?.record(in: log) }
            if shortcut != nil {
                answer = EverydayDecider.local(candidates.first.map { .candidate(id: $0.id) } ?? .wait, batch)
            } else if let local = StepCandidates.localClose(batch) {
                answer = local
            } else {
                if trigger.kind == .request {
                    batch.observation.recentlyOnScreen = await perception.recentScreen(for: raw)
                    guard mine == epoch else { return .cancelled }
                }
                do {
                    if let attempt {
                        let call = Task { [decider, batch] in try await attempt.decide(decider, batch) }
                        pending = call
                        defer { if mine == epoch { pending = nil } }
                        answer = try await withTaskCancellationHandler { try await call.value } onCancel: { call.cancel() }
                    } else {
                        answer = try await HostedStep.$localStep.withValue(true) { try await decider.decide(batch) }
                    }
                } catch {
                    if attempt?.missed == true {
                        guard await isCurrent(mine, mark), SpeechTiming.current?.cancelled != true else { return .cancelled }
                        guard retry(model) else { return .tooSlow }
                        continue
                    }
                    return await isCurrent(mine, mark) ? .undecided : .cancelled
                }
            }
            guard await isCurrent(mine, mark) else { return .cancelled }
            guard SpeechTiming.current?.cancelled != true else { return .cancelled }
            guard answer.isConsistent(with: batch) else { return .undecided }
            guard answer.forMe.value else { return .notForMe }
            if last != nil, answer.taskDone.value || answer.action == .done { return changed ? .done : .unchanged }
            // Before any step "done" is a guess, and it ended requests nobody had started. Only a site that is
            // in front already needs no step.
            if last == nil, answer.taskDone.value || answer.action == .done, Self.isAlreadyOpen(answer.action, batch) { return .alreadyOpen }

            switch answer.action {
            case .done: return .unchanged
            case .askVision:
                // It may be on the screen and not in the list, with its text still being read. Once per step.
                guard !waitedForText else { return .needsVision }
                waitedForText = true
                let end = Mono.now() + Self.textWaitS
                var text = await perception.screenText()
                while text == .pending, Mono.now() < end {
                    try? await Task.sleep(for: .milliseconds(50))
                    guard await isCurrent(mine, mark) else { return .cancelled }
                    text = await perception.screenText()
                }
                guard text == .new else { return await isCurrent(mine, mark) ? .needsVision : .cancelled }
            case .wait:
                waits += 1
                guard waits <= limits.waits else { return .stuck }
                try? await Task.sleep(for: .milliseconds(limits.waitMs))
            case .candidate(let id):
                guard answer.actionP >= Self.confidenceFloor else { return .undecided }
                guard var pick = batch.candidates.first(where: { $0.id == id }) else { return .stuck }
                if case .clickElement = pick.action, let label = pick.label, !StepCandidates.authorized(label, by: raw) { return .stuck }
                if case .pressEnter = pick.action, Set(StepCandidates.tokens(raw)).isDisjoint(with: ["enter", "return", "send", "submit", "search", "find", "google", "look", "play"]) { return .stuck }
                let span = spans.payload(text: answer.textSpan ?? pick.payload ?? "")
                if case .typeText(_, let placement) = pick.action {
                    guard let span else { return .stuck }
                    pick.action = .typeText(text: span.text, placement: placement)
                    pick.payload = span.text
                }
                if let last, last.action == pick.action, !pick.action.repeatable, last.before.sameScreen(as: seen) { return .stuck }
                if dryRun, shown.contains(where: { $0.action == pick.action }) { return .stuck }
                let key = Self.key(pick, on: seen), range = pick.action.types ? span?.range : nil
                if let key, acted.contains(key) { return .repeated }
                if let range, let before = typed.first(where: { $0.overlaps(range) }) {
                    // The words are in and nothing was asked for after them: there is nothing left to do.
                    if let last, last.action.types, changed, last.outcome.verification.outcome != .failed, Self.nothingAfter(before, in: raw) { return .done }
                    return .repeated
                }
                guard steps < limits.steps else { return .tooManySteps }
                if let speech = SpeechTiming.current {
                    guard await speech.waitIfNeeded(for: pick), await isCurrent(mine, mark) else { return .cancelled }
                }
                let selection = Pick(candidate: pick, span: span?.range, riskHigh: answer.risk.level >= .high, unsure: false, observation: seen, mark: mark, trigger: trigger, lastStepEnded: ended)
                let outcome = await HostedStep.$current.withValue(dryRun ? nil : attempt) { await run(selection) }
                if attempt?.missed == true {
                    guard await isCurrent(mine, mark), SpeechTiming.current?.cancelled != true else { return .cancelled }
                    guard retry(model) else { return .tooSlow }
                    continue
                }
                steps += 1; waits = 0; emptyLooks = 0; waitedForText = false
                ended = Mono.now()
                guard mine == epoch else { return .cancelled }
                // A No from the user, a refusal and a failure all end the request: none is retried.
                if outcome.result.status == .failed { return .failed(outcome.result.detail) }
                if !dryRun, shortcut != nil {
                    guard outcome.result.status == .acknowledged, outcome.verification.outcome != .failed else {
                        return .failed(outcome.result.detail)
                    }
                    shortcut?.removeFirst()
                    if shortcut?.isEmpty == true { return .done }
                }
                // The executor verified exit. Never send the newly exposed window to a decider.
                if !dryRun, case .closeApp = pick.action {
                    guard await isCurrent(mine, mark) else { return .cancelled }
                    return outcome.result.status == .acknowledged && outcome.verification.outcome == .verified
                        ? .done : .failed(outcome.result.detail)
                }
                if let key { acted.insert(key) }
                if let range { typed.append(range) }
                last = (pick.action, outcome, seen, DeciderPromptBuilder.stepText(pick, rows: DeciderPromptBuilder.repeatedControls(in: seen)))
                if dryRun {
                    shown.append((pick.action, pick.plainWords))
                    if pick.action.leavesTheScreen { return .stuck }
                }
                // A second Return, Escape or Back is never caught as a repeat. The field it left and a short quiet
                // must not pass for its result, so these get the whole wait.
                noticed = await settle(from: pick.action.needsFullSettle ? nil : await before, mine)
            }
            guard mine == epoch else { return .cancelled }
            misses = 0
            if case .candidate = answer.action { since = ended ?? Mono.now() }
            else { since = Mono.now() }
        }
    }
}

extension TypedLoop {
    /// Match the entire command to the actual action. A verb alone cannot rule out
    /// more work. Leave free-form text, searches and compound requests to the decider.
    static func coversRequest(_ raw: String, action: Action, on screen: Observation) -> Bool {
        guard !raw.contains(where: { ",;\n&".contains($0) }) else { return false }
        var words = StepCandidates.tokens(raw)
        if words.first == "please" { words.removeFirst() }
        if words.last == "please" { words.removeLast() }
        guard let verb = words.first,
              Set(words).isDisjoint(with: ["and", "then", "before", "after", "also", "next", "until", "or"]) else { return false }
        let rest = Array(words.dropFirst())
        switch action {
        case .clickElement(let id):
            guard ["click", "tap", "press"].contains(verb),
                  let target = screen.elements.first(where: { $0.id == id }) else { return false }
            let name = StepCandidates.tokens(target.text)
            guard !name.isEmpty else { return false }
            return rest == name || rest == ["on"] + name || rest == ["the"] + name
                || rest == ["on", "the"] + name
        case .openApp(_, let name):
            return ["open", "launch", "start"].contains(verb) && !rest.isEmpty && rest == StepCandidates.tokens(name)
        case .openSite(_, let label):
            guard ["open", "visit"].contains(verb), !rest.isEmpty else { return false }
            return rest == StepCandidates.tokens(label)
        case .pressEnter: return words == ["press", "enter"] || words == ["press", "return"]
        case .pressEscape: return words == ["press", "escape"] || words == ["press", "esc"]
        case .goBack: return words == ["go", "back"]
        case .scroll(let direction, .page): return words == ["scroll", direction.rawValue]
        default: return false
        }
    }

    /// Whether the request ends with these words, apart from a "please" or a "for me".
    static func nothingAfter(_ range: Range<Int>, in raw: String) -> Bool {
        let rest = Transcript.tokens(raw).dropFirst(range.upperBound).joined(separator: " ").lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
        return rest.isEmpty || Spans.fillers.contains(rest)
    }

    /// The words name one site, the front tab is on it, and the decider has nothing else in mind than opening it.
    /// An address with a path is another matter: only the tab's host is known.
    static func isAlreadyOpen(_ picked: StepAction, _ batch: DecisionBatch) -> Bool {
        let sites = batch.candidates.filter { if case .openSite = $0.action { true } else { false } }
        guard sites.count == 1, case .openSite(let address, _) = sites[0].action, let url = URL(string: address), let front = batch.observation.pageHost,
              url.host?.replacingOccurrences(of: "www.", with: "") == front, ["", "/"].contains(url.path) else { return false }
        if case .candidate(let id) = picked { return id == sites[0].id }
        return true
    }

    /// Waits for the screen to change and go quiet. One that shows no change, never goes quiet or gives no
    /// fingerprint gets the whole `settleMs`.
    /// - Returns: when the first change was seen, for the log.
    private func settle(from before: Int?, _ mine: Int) async -> Double? {
        let end = Mono.now() + Double(limits.settleMs) / 1000
        var last = before, noticed: Double?, quietSince: Double?
        var left: Int { max(0, Int(((end - Mono.now()) * 1000).rounded(.up))) }
        while mine == epoch {
            guard left > 0 else { break }
            guard let was = last, let now = await perception.fingerprint(app: await app()) else {
                try? await Task.sleep(for: .milliseconds(left))
                break
            }
            if now != was { last = now; quietSince = Mono.now(); noticed = noticed ?? quietSince }
            else if let quietSince, (Mono.now() - quietSince) * 1000 >= Double(limits.quietMs) { break }
            try? await Task.sleep(for: .milliseconds(min(limits.checkMs, left)))
        }
        return noticed
    }

    /// What makes two steps the same one, without element ids: those are numbered again on every look. Two
    /// buttons with the same label count as one. Nil for typing, which goes by the words, and for what may be
    /// repeated (scrolling, going back, Return and Escape).
    static func key(_ c: Candidate, on seen: Observation) -> String? {
        guard !c.action.repeatable, !c.action.types else { return nil }
        let what: String = switch c.action {
        case .clickElement(let id): seen.element(id: id).map { $0.role + "|" + label($0.text) } ?? id
        case .openApp(let bundleId, _): bundleId.lowercased()
        case .menuItem(_, let path): path
        case .openSite(let url, _), .webSearch(let url, _, _): url
        default: ""
        }
        return c.action.kind + "|" + what
    }

    /// A count in a label changes with every press ("Add (1)", "Add (2)"), so digits are left out unless the
    /// label is nothing else, as on a calculator.
    private static func label(_ text: String) -> String {
        let words = text.lowercased().filter { !$0.isNumber }
        return words.contains(where: \.isLetter) ? words : text.lowercased()
    }
}

private extension Action {
    /// Repeatable, and a second one can do harm: submit twice, or leave a page too many. Scrolling cannot.
    var needsFullSettle: Bool {
        switch self {
        case .pressEnter, .pressEscape, .goBack: true
        default: false
        }
    }
    var types: Bool { if case .typeText = self { true } else { false } }
}

extension Observation {
    /// Whether two looks show the same thing, whenever they were taken. Text read from the screen is left out, since
    /// it can arrive in between, and so are ids, which can change with it.
    func sameScreen(as other: Observation) -> Bool {
        var a = withoutScreenText(), b = other.withoutScreenText()
        for i in a.elements.indices { a.elements[i].id = "" }
        for i in b.elements.indices { b.elements[i].id = "" }
        for i in a.withheld.indices { a.withheld[i].id = "" }
        for i in b.withheld.indices { b.withheld[i].id = "" }
        a.snapshotId = ""; b.snapshotId = ""
        a.takenAt = 0; b.takenAt = 0
        a.tookMs = 0; b.tookMs = 0
        a.texts = []; b.texts = []
        return a == b
    }
}
