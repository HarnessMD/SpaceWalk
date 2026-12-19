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
        var hard = false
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
        case notChecked
        case skipped(String)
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
        case tooManySteps, tooSlow, timedOut, missingTarget(String)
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
    private let execute: Run
    private var history: [HardContext.Step] = []
    private var acted = false
    // A late change can confirm the last acknowledged input on the next planning look.
    private var pendingReadback: Observation?
    private var miss: HardContext.Step?
    private var protected = false
    private var recovery = RecoveryState()

    func followUp(_ command: RecoveryCommand, input: Double) async -> End {
        switch command {
        case .more:
            guard let action = recovery.more else {
                notice("There’s no scroll or volume change to repeat.")
                return .done
            }
            let mine = epoch, before = await mark()
            let seen = await perception.observe(app: await app())
            let candidate = Candidate(id: "more", snapshotId: seen.snapshotId, action: action,
                                      expectedPostcondition: "Repeat one step")
            return await localStep(candidate, on: seen, tier: "local_shortcut", steps: ["More"],
                                   mine, dryRun(), before)
        case .retry, .carryOn:
            guard let request = recovery.take(command) else {
                notice(command == .retry ? "No failed request I can safely retry." : "No stopped steps left to run.")
                return .done
            }
            return await start(request, input: input)
        default: return .cancelled
        }
    }

    private var dispatched: Set<String> = []
    /// What ran in this request and how it ended, in our words, for the live brain.
    private var ran: [JSONValue] = []
    /// The live brain gave this request back, so it goes the way it goes without one.
    private var liveProblem: String?
    private var macOnly = false
    private var liveRequest = false
    private var withoutBrain = false

    private var destination: DestinationCheck?

    /// Recheck only the destination, before selecting or executing a dependent step.
    private func waitForDestination(_ next: @autoclosure () -> String?, _ mine: Int, _ mark: Int) async -> End? {
        guard let check = destination else { return nil }
        let deadline = Mono.now() + 3
        while Mono.now() < deadline {
            guard await isCurrent(mine, mark) else { return .cancelled }
            if await check.ready(deadline), Mono.now() <= deadline {
                guard await isCurrent(mine, mark) else { return .cancelled }
                destination = nil
                pendingReadback = nil
                if let last = history.last, last.result == "unknown" {
                    history[history.count - 1] = .init(id: last.id, target: last.target, result: "verified")
                }
                await perception.invalidate()
                return nil
            }
            do { try await Task.sleep(for: .milliseconds(45)) } catch { return .cancelled }
        }
        guard await isCurrent(mine, mark) else { return .cancelled }
        return because("destination_unchecked", next().map(End.skipped) ?? .notChecked)
    }

    private func run(_ pick: Pick) async -> ExecutionOutcome {
        let mine = epoch
        if !dryRun() {
            recovery.attempt(pick.candidate.action, irreversible: Self.irreversible(pick.candidate, on: pick.observation))
        }
        var attempt = pick
        // A failed first attempt is not the result of the whole request.
        if macOnly { attempt.hard = true }
        let outcome = await execute(attempt)
        guard mine == epoch else { return outcome }
        if !dryRun(), outcome.result.status == .acknowledged, outcome.verification.outcome == .unknown {
            switch pick.candidate.action {
            case .openApp(let bundle, let name):
                destination = outcome.destination ?? DestinationCheck { [perception] _ in
                    let front = await perception.observeApp(nil)
                    return !front.unavailable && (bundle.isEmpty ? front.app.name == name : front.app.bundleId == bundle)
                }
            case .workflow(.visit), .workflow(.back), .workflow(.forward), .workflow(.reload):
                destination = outcome.destination
            case .workflow(.newTab), .workflow(.reopen), .workflow(.close), .workflow(.title), .workflow(.number), .workflow(.cycle):
                // App identity alone cannot disambiguate tabs.
                destination = outcome.destination ?? DestinationCheck { _ in false }
            default: break
            }
        }
        if !dryRun(), outcome.result.status != .failed {
            recovery.remember(pick.candidate.action)
        }
        guard hardPlanner != nil else { return outcome }
        let seen = pick.observation
        // Launching an app uses no content from the outgoing window. HARD checks
        // the fresh front and tree below. Never release an earlier private interaction.
        let privateOrigin = seen.localOnly || ContextStore.blocked(seen.app.bundleId)
        if privateOrigin {
            switch pick.candidate.action {
            case .openApp, .pim(.inbox): break
            case .pim(.compose(let plan)) where plan.opensMail: break
            default: protected = true
            }
        }
        let failed = outcome.verification.outcome == .failed
        let result = failed ? "verification_failed:" + outcome.verification.evidence.rawValue
            : outcome.result.status == .failed ? "step_failed" : outcome.verification.outcome.rawValue
        let step = HardContext.Step(id: pick.candidate.action.kind, target: privateOrigin ? nil : pick.candidate.targetElementId, result: result)
        dispatched.insert(Self.replayKey(pick.candidate, on: seen))
        if Self.irreversible(pick.candidate, on: seen) { dispatched.insert("irreversible") }
        pendingReadback = outcome.result.status == .acknowledged && outcome.verification.outcome == .unknown
            && !Self.irreversible(pick.candidate, on: seen) ? seen : nil
        history.append(step)
        if !dryRun(), outcome.result.status == .acknowledged { acted = true }
        if hardPlanner?.brain?.isOn == true {
            // A step that was refused did not run and may be tried again, unless it cannot be taken back.
            if outcome.result.status == .acknowledged || Self.final(pick.candidate, on: seen) { dispatched.insert(Self.liveKey(pick.candidate, on: seen)) }
            if Self.sends(pick.candidate, on: seen) { dispatched.insert("sent") }
            if outcome.result.status == .acknowledged { ran.append(["step": .string(pick.candidate.plainWords), "result": .string(outcome.verification.outcome.rawValue)]) }
        }
        if failed {
            // Do not send a refused local operation or replay an uncertain press.
            switch pick.candidate.action {
            case .workflow(.button), .workflow(.link), .workflow(.visit), .systemWorkflow(.dark),
                 .systemWorkflow(.space), .systemWorkflow(.close), .pim(.compose), .pim(.draft):
                break
            default: miss = step
            }
        }
        return outcome
    }
    private let dryRun: @Sendable () -> Bool
    private let log: RunLog?
    private let notice: @Sendable (String) -> Void
    private let stage: @Sendable (String) -> Void
    private let router: Router
    private let planner: any Planner
    /// The trained command picker, when its model is installed: it reads the whole request before the rules do.
    private let picker: (any CommandPicker)?
    /// The trained on-device planner, for requests the picker flags as several steps.
    private let localPlanner: (any Planner)?
    private let hardPlanner: HardPlanner?
    private let workflows: [any WorkflowRegistry]
    private let checklist: @Sendable (PlanChecklist) -> Void
    /// The newest look, to tell which route runs a plan's step.
    private var lastSeen: Observation?
    /// The end of the plan step that stopped a plan: a refusal, a stop or a dry run's list.
    private var planStepEnd: End?
    private var pending: Task<StepDecisions, Error>?
    private var epoch = 0
    private var shown: [(action: Action, words: String)] = []
    /// The user's words of the latest request, for `resume`.
    private var words: String?
    /// One that was replaced can still be waiting for its decider.
    private var running = 0
    /// - Parameters:
    ///   - app: the app the task is pinned to, asked before every look. nil means the one in front.
    ///   - apps: the apps installed on this Mac, so the user can open one that is not in `Config.apps`.
    ///   - stage: the name of what starts now ("Looking…", "Deciding…"), for the notch. Ours, never the user's words.
    ///   - planner, workflows: pick catalog workflows from the router's shortlist, and run the ones no older route runs.
    ///   - picker, localPlanner: the trained on-device models. Nil (no model installed) keeps today's path exactly.
    ///   - checklist: a plan's steps as they tick, for the notch. Its labels can hold the user's words: never logged.
    ///   - dryRun: asked once, when a request starts. `run` shows steps and does nothing, so the screen never answers. Each action is shown
    ///     once, and the request ends with the list instead of `done` or `unchanged`.
    public init(perception: any Perceiving, decider: any Decider, customInstructions: String = "", limits: Limits = Limits(), apps: [Config.AppEntry] = [], dryRun: @autoclosure @escaping @Sendable () -> Bool = false,
                log: RunLog? = nil, notice: @escaping @Sendable (String) -> Void = { _ in }, stage: @escaping @Sendable (String) -> Void = { _ in },
                checklist: @escaping @Sendable (PlanChecklist) -> Void = { _ in }, mark: @escaping @Sendable () async -> Int = { 0 }, app: @escaping @Sendable () async -> AppIdentity? = { nil },
                router: Router = .shared, planner: any Planner = RulePlanner(), picker: (any CommandPicker)? = nil, localPlanner: (any Planner)? = nil, hardPlanner: HardPlanner? = nil,
                workflows: [any WorkflowRegistry] = WorkflowRegistries.standard, run: @escaping Run) {
        self.log = log; self.notice = notice; self.stage = stage
        self.router = router; self.planner = planner; self.picker = picker; self.localPlanner = localPlanner; self.hardPlanner = hardPlanner; self.workflows = workflows; self.checklist = checklist
        self.perception = perception; self.decider = decider; self.customInstructions = customInstructions; self.limits = limits; self.apps = apps; self.mark = mark; self.app = app; self.execute = run; self.dryRun = dryRun
    }

    /// Ends the request that is running. Its step in flight is the runner's to stop.
    public func stop() async {
        if running > 0, !dryRun() { recovery.finish(.cancelled) }
        pending?.cancel()
        epoch += 1
        await hardPlanner?.brain?.cancel()
        await perception.readText(false)
    }

    /// How long a step waits for text that is still being read.
    static let textWaitS = 1.5

    /// Notes the guard that fired, for `request_end`: a token of ours, never the user's words or the screen's.
    private nonisolated func because(_ why: String, _ end: End) -> End {
        RequestTimeline.current?.note(why: why)
        return end
    }

    private func isCurrent(_ mine: Int, _ before: Int) async -> Bool { await mark() == before && mine == epoch && !Task.isCancelled }

    /// The same request again, from a fresh look at the screen. Nothing happens if there was none.
    public func resume(input: Double = Mono.now()) async -> End {
        guard let words else { return .cancelled }
        return await start(words, input: input)
    }

    /// `transcript` is the user's own words, never screen text. Replaces a request that is still running.
    public func start(_ transcript: String, input: Double = Mono.now()) async -> End {
        pending?.cancel()
        epoch += 1
        guard let raw = RequestGuard.resolved(transcript) else { words = nil; return .cancelled }
        words = raw
        recovery.begin(raw)
        shown = []
        history = []; acted = false; destination = nil; pendingReadback = nil; miss = nil; protected = false; dispatched = []
        ran = []; withoutBrain = false; liveRequest = false; macOnly = false; liveProblem = nil
        let mine = epoch, dry = dryRun()
        running += 1
        let request = Task {
            let requestMark = await mark()
            await perception.readText(true)
            if let planner = self.hardPlanner, let brain = planner.brain, brain.isOn,
               RequestTimeline.current?.source != .early {
                let keyed = await brain.hasKey()
                guard await self.isCurrent(mine, requestMark) else { return End.cancelled }
                if keyed {
                    let local = await self.basic(raw, mine, dry, input, requestMark)
                    guard await self.isCurrent(mine, requestMark) else { return .cancelled }
                    self.macOnly = false
                    if let local {
                        switch local {
                        case .cancelled, .done, .shown, .alreadyOpen, .notChecked, .notForMe: return local
                        default: break
                        }
                    }
                    self.liveRequest = true
                    if let end = await self.live(raw, planner, mine, dry, requestMark) { return end }
                    guard await self.isCurrent(mine, requestMark) else { return .cancelled }
                    if local == nil, self.dispatched.isEmpty {
                        self.macOnly = true
                        let fallback = await self.runLocal([raw], mine, dry, input, requestMark)
                        switch fallback {
                        case .done, .alreadyOpen, .shown, .notChecked, .cancelled: return fallback
                        default: break
                        }
                    }
                    let reason = self.liveProblem ?? "SpaceWalk can’t share this screen."
                    self.notice("Failed: " + reason)
                    return .failed(reason)
                }
                self.withoutBrain = true
            }
            let end = await self.queue(raw, mine, dry, input, requestMark)
            guard mine == self.epoch, let hardPlanner = self.hardPlanner, !Task.isCancelled else { return end }
            if !dry, self.miss == nil, end == .unchanged, let last = self.history.last {
                self.miss = .init(id: last.id, target: last.target, result: "unchanged")
            }
            guard self.miss != nil else { return end }
            return await self.hard(raw, hardPlanner, mine, dry, requestMark)
        }
        let timer = Task {
            try await Task.sleep(for: .seconds(30))
            if self.liveRequest { try await Task.sleep(for: .seconds(150)) }
            request.cancel()
        }
        let result = await withTaskCancellationHandler { await request.value } onCancel: { request.cancel() }
        timer.cancel()
        let end: End = request.isCancelled && mine == epoch && !Task.isCancelled ? .timedOut : result
        if end == .timedOut { RequestTimeline.current?.note(why: liveRequest ? "request_limit:180000" : "request_limit:30000") }
        if end == .cancelled {
            RequestTimeline.current?.note(why: mine != epoch ? "superseded" : SpeechTiming.current?.cancelled == true ? "kept_speaking" : Task.isCancelled ? "task_cancelled" : "interrupted")
        }
        if !dry, mine == epoch { recovery.finish(end) }
        if mine == epoch { destination = nil; pendingReadback = nil }
        running -= 1
        if running == 0 { await perception.readText(false) }
        guard dry, mine == epoch, end != .tooSlow, end != .timedOut, !shown.isEmpty else { return end }
        switch end {
        case .cancelled, .failed, .unreadable: return end
        default: return .shown(shown.map(\.words))
        }
    }

    private struct Progress {
        var goal: String?
        var results: [String] = []
        var count = 0
        var sortedVideos = false
    }

    // Use the same gated, cancellable runner as every other local workflow.
    private func compose(_ plan: ComposeRequest, _ mine: Int, _ dry: Bool, _ mark: Int) async -> End {
        let seen = await perception.observe(app: await app())
        let candidate = PIMWorkflow.compose(plan).candidate(on: seen)
        return await localStep(candidate, on: seen, tier: plan.instruction == nil ? "local_compose" : "compose",
                               steps: plan.steps, mine, dry, mark)
    }

    private func localStep(_ candidate: Candidate, on seen: Observation, span: Range<Int>? = nil, tier: String, steps: [String],
                           _ mine: Int, _ dry: Bool, _ mark: Int) async -> End {
        if let speech = SpeechTiming.current, !(await speech.waitIfNeeded(for: candidate)) { return .cancelled }
        guard await isCurrent(mine, mark) else { return .cancelled }
        RequestTimeline.current?.decided(tier: tier)
        let out = await run(Pick(candidate: candidate, span: span, riskHigh: false, unsure: false,
                                 observation: seen, mark: mark))
        RequestTimeline.current?.stepRan()
        guard await isCurrent(mine, mark) else { return .cancelled }
        guard out.result.status == .acknowledged else { return .failed(out.result.detail) }
        if dry {
            shown.append(contentsOf: steps.map { (candidate.action, $0) })
            return .shown(steps)
        }
        if out.verification.outcome == .unknown, Self.irreversible(candidate, on: seen) { return .notChecked }
        return out.verification.outcome == .failed ? .unchanged : .done
    }

    private func video(_ target: SiteTarget, _ seen: Observation, _ mine: Int, _ dry: Bool, _ mark: Int) async -> End {
        guard !seen.localOnly, !seen.unavailable,
              let candidate = await SiteShortcuts.Step.target(target).candidate(on: seen, using: perception)
        else { return .missingTarget(target.name) }
        return await localStep(candidate, on: seen, tier: "local_shortcut", steps: [target.step], mine, dry, mark)
    }

    private func mail(_ route: MailRoute, _ goal: String, _ mine: Int, _ dry: Bool, _ mark: Int) async -> End {
        let seen = await perception.observe(app: await app())
        let words = SpokenCommand.shortcut(goal).lowercased()
            .replacingOccurrences(of: #"\S+@\S+"#, with: "recipient", options: .regularExpression)
            .replacingOccurrences(of: #"\s+(?:body|saying|that says)\b.*"#, with: "", options: .regularExpression)
        let gmail: Bool
        if words.range(of: #"\bg\s?mail\b"#, options: .regularExpression) != nil || seen.pageHost == "mail.google.com" {
            gmail = true
        } else if words.contains("apple mail") {
            gmail = false
        } else {
            gmail = await (perception as? any MailResolving)?.prefersGmail(on: seen) ?? false
        }
        let flow = route.workflow(gmail: gmail)
        let steps: [String], tier: String
        if case .compose(let request) = flow {
            steps = request.steps
            tier = request.instruction == nil ? "local_compose" : "compose"
        } else {
            steps = [flow.label]
            tier = "local_shortcut"
        }
        return await localStep(flow.candidate(on: seen), on: seen, tier: tier, steps: steps, mine, dry, mark)
    }

    private func play(_ title: String, _ mine: Int, _ dry: Bool, _ input: Double, _ mark: Int) async -> End {
        let seen = await perception.observe(app: await app())
        guard !seen.unavailable, !seen.unreadable, !seen.blackedOut, seen.focusedField?.secure != true else { return noMatch() }
        let player: Player
        if let front = Player.front(seen) { player = front }
        else { player = await (perception as? any PlayerResolving)?.backgroundPlayer() ?? .youtube }
        guard await isCurrent(mine, mark) else { return .cancelled }
        if player == .youtube || player == .spotify {
            var progress = Progress()
            let target = player == .youtube ? "youtube" : "spotify"
            return await go("play \(title) on \(target)", mine, dry, input, mark, &progress, mode: .words(tier: "local_shortcut"))
        }
        guard let term = title.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { return noMatch() }
        let search: Action
        switch player {
        case .music: search = .appleMusicSearch(query: title)
        case .musicWeb: search = .openSite(url: "https://music.apple.com/search?term=" + term, label: "Apple Music")
        case .spotifyWeb: search = .openSite(url: "https://open.spotify.com/search/" + term, label: "Spotify")
        default: return noMatch()
        }
        let candidate = Candidate(id: "music_search", snapshotId: seen.snapshotId, action: search,
                                  expectedPostcondition: "Music search results")
        let result = await localStep(candidate, on: seen, tier: "local_shortcut", steps: [candidate.plainWords, "Play result"], mine, dry, mark)
        guard !dry, result == .done || result == .unchanged else { return result }
        // Never press global Resume or a similarly named control on another page.
        let wanted = Set(StepCandidates.tokens(title)).subtracting(["by", "the", "feat"])
        for _ in 0..<12 {
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return .cancelled }
            guard await isCurrent(mine, mark) else { return .cancelled }
            await perception.invalidate()
            let page = await perception.observe(app: await app())
            guard !page.localOnly, !page.unavailable, Player.front(page) == player else { continue }
            guard !wanted.isEmpty, let hit = page.elements.first(where: {
                guard $0.role == "button", !$0.secure, $0.fromPixels != true, $0.hasTwin != true, !Config.isDenied(text: $0.text) else { return false }
                let words = StepCandidates.tokens($0.text)
                return words.first == "play" && wanted.isSubset(of: words.dropFirst())
            }) else { continue }
            let click = Candidate(id: "music_hit", snapshotId: page.snapshotId, action: .clickElement(elementId: hit.id),
                                  targetElementId: hit.id, expectedPostcondition: "Playback changed", label: hit.text)
            return await localStep(click, on: page, tier: "local_shortcut", steps: ["Play result"], mine, dry, mark)
        }
        return .missingTarget("a matching Play button")
    }

    private func queue(_ goal: String, _ mine: Int, _ dry: Bool, _ input: Double, _ mark: Int) async -> End {
        let conditional = RequestGuard.inspect(goal) == .hard
        if conditional || RequestGuard.ambiguousAction(goal) {
            if !conditional && RequestTimeline.current?.source == .handsFree { return noMatch() }
            if hardPlanner != nil { return escalate("hard") }
            let reason = conditional ? "Add a model key to check that condition."
                                     : "Add a model key to interpret that request."
            notice("Failed: " + reason)
            return .failed(reason)
        }
        if decider is EverydayDecider {
            if let parts = localSequence(goal) {
                return await runLocal(parts, mine, dry, input, mark)
            }
            let command = StepCandidates.tokens(SpokenCommand.shortcut(goal))
            // A whole close command must also beat the older picker without a route head.
            // Use the normal browser workflow, including its last-tab and pending-edit checks.
            if BrowserEditWorkflow.match(goal) == .close || command == ["close", "this", "tab"] {
                var progress = Progress()
                let end = await go("close this tab", mine, dry, input, mark, &progress, mode: .words(tier: "local_shortcut"))
                return end == .done && destination != nil ? .notChecked : end
            }
            if let verb = command.first, ["quit", "close", "quick", "quite", "clothes"].contains(verb),
               command.count > 1, !hasSecondCommand(goal) {
                let seen = await perception.observeApp(await app())
                if verb == "quit" || verb == "close" {
                    if let candidate = StepCandidates.closeRequest(goal, apps: apps, screen: seen)?.first,
                       !seen.unavailable, seen.app.bundleId != Config.lockScreenBundleId {
                        return await localStep(candidate, on: seen, tier: "local_shortcut",
                                               steps: [candidate.plainWords], mine, dry, mark)
                    }
                } else if let voice = RequestTimeline.current?.source, voice == .handsFree || voice == .hold {
                    // "quiet music" asks for less sound. For admitted sound-alikes, match
                    // the full running name only, never an installed alias or a partial name.
                    let matches = await perception.regularApps().filter {
                        command.dropFirst().elementsEqual(StepCandidates.tokens($0.name))
                    }
                    // No such app: "quick note buy milk" is a request of its own and goes on below.
                    if let target = matches.first {
                        guard matches.count == 1, target.pid > 0,
                              StepCandidates.mayClose(target.bundleId), !seen.unavailable,
                              seen.app.bundleId != Config.lockScreenBundleId else { return unmatched() }
                        let entry = Config.AppEntry(option: "", name: target.name, bundleId: target.bundleId, spoken: "")
                        let candidate = StepCandidates.quitCandidate(entry, on: seen)
                        return await localStep(candidate, on: seen, tier: "local_shortcut",
                                               steps: [candidate.plainWords], mine, dry, mark)
                    }
                }
            }
            if Playback.withdrawn(command) { return .cancelled }
            if Playback.game(command) { return noMatch() }
            if command == ["play"] || command == ["play", "it"] {
                let seen = await perception.observe(app: await app())
                guard let resume = StepCandidates.music("play", on: seen)?.first else { return noMatch() }
                return await localStep(resume, on: seen, tier: "local_shortcut", steps: ["Play"], mine, dry, mark)
            }
            if command.last == "chalao" {
                let open = "open " + command.dropLast().joined(separator: " ")
                if StepCandidates.openRequest(open, apps: apps) != nil {
                    var progress = Progress()
                    return await go(open, mine, dry, input, mark, &progress, mode: .words(tier: "local_shortcut"))
                }
            }
            if let title = Playback.title(goal) { return await play(title, mine, dry, input, mark) }
        }
        if macOnly { return .undecided }
        // A route head decides on the entire transcript, before local composition or clause splitting.
        if hardPlanner != nil, RequestTimeline.current?.source != .handsFree { stage("Thinking…") }
        if picker != nil { RequestTimeline.current?.mark(.decisionStart) }
        var first: PickerResult?
        var whole = false
        if decider is EverydayDecider, let picker {
            // An exact local rule that takes the whole request goes before the route head, and needs no picker to be ready:
            // "lock my screen" never waits for a model and never reaches a hosted one.
            let exact = wholeLocal(goal)
            // Never turn a cold start into permission to hand a request to the hosted planner.
            let deadline = Mono.now() + 1.5
            while !exact, picker.isLoading, Mono.now() < deadline {
                do { try await Task.sleep(for: .milliseconds(20)) } catch { return .cancelled }
                guard mine == epoch, !Task.isCancelled else { return .cancelled }
            }
            if !exact, picker.isLoading {
                let reason = "SpaceWalk is still starting. Try again in a moment."
                notice("Failed: " + reason)
                return .failed(reason)
            }
            // A picker that could not load leaves the path a Mac without one takes.
            first = try? picker.pick(PickerPolicy.withoutFillers(goal))
            whole = exact && (first == nil || first?.routeHead != nil)
        }
        if !whole, let first, let title = Playback.title(goal, picked: first) {
            return await play(title, mine, dry, input, mark)
        }
        if !whole, let first, let head = first.routeHead {
            switch head {
            case .hard: return escalate("hard")
            case .none:
                // NONE is terminal even when the local click cannot be verified.
                // Hands-free hears talk that isn't for SpaceWalk: there, only words that ask for a click may click.
                let asked = goal.range(of: #"(?i)\b(?:click|press|tap|hit|select|choose|check|uncheck|tick|untick)\b"#, options: .regularExpression) != nil
                guard RequestTimeline.current?.source != .handsFree || asked,
                      let picker, let seen = ModelScreen.visible(RequestTimeline.current?.context?.snapshot()),
                      let id = picker.click(goal, elements: seen.elements),
                      let element = seen.element(id: id), !element.secure, element.hasTwin != true,
                      !element.text.isEmpty, StepCandidates.authorized(element.text, by: goal),
                      ModelScreen.visible(RequestTimeline.current?.context?.snapshot())?.snapshotId == seen.snapshotId
                else { return noMatch() }
                let click = Candidate(id: "screen_click", snapshotId: seen.snapshotId, action: .clickElement(elementId: id),
                                      targetElementId: id, payload: nil, expectedPostcondition: "verified screen change", label: element.text)
                let end = await localStep(click, on: seen, tier: "click_picker", steps: ["Click"], mine, dry, mark)
                // A failed check after the click sets `miss`, which would hand this request to the hosted planner.
                miss = nil
                return end == .unchanged ? noMatch() : end
            case .plan:
                if await brainTakes() { return escalate("live") }
                guard let localPlanner else { return escalate("planner_missing") }
                return await planPicked(goal, ids: first.shortlist, planner: localPlanner, mine, dry, mark) ?? escalate("plan_empty")
            case .easy: break
            }
        }
        // Exact mail, previous-app and lock requests are local: decide them before the picker can call them unsure.
        if decider is EverydayDecider, let route = MailRoute.match(goal) {
            return await mail(route, goal, mine, dry, mark)
        }
        if decider is EverydayDecider, let flow = SystemWorkflow.match(goal), flow == .previousApp || flow == .lock {
            var progress = Progress()
            return await go(goal, mine, dry, input, mark, &progress, mode: .words(tier: "local_shortcut"))
        }
        if whole {
            var progress = Progress()
            return await go(goal, mine, dry, input, mark, &progress, mode: .words(tier: "local_shortcut"))
        }
        if let first, first.routeHead == nil, first.multi <= PickerPolicy.multiThreshold, first.noneProbability > first.confidence, !Self.exactLocal(goal) {
            return noMatch()
        }
        if let first, first.routeHead == nil, first.multi <= PickerPolicy.multiThreshold,
           let picker, first.confidence < picker.schema.threshold, let decision = unsure(goal, first) { return decision }
        if decider is EverydayDecider, let request = ComposeRequest.match(goal) {
            return await compose(request, mine, dry, mark)
        }
        // A title must survive the picker and take precedence over generic web.button.
        if decider is EverydayDecider, let target = SiteShortcuts.video(goal) {
            let seen = await perception.observe(app: await app())
            if ["youtube.com", "www.youtube.com", "m.youtube.com"].contains(seen.pageHost) {
                return await video(target, seen, mine, dry, mark)
            }
        }
        // Dictated words stay whole: "type milk and eggs" is one request.
        let clauses = router.keepsWhole(goal) ? [goal] : Questions.goalClauses(goal, preservingPIM: decider is EverydayDecider)
        let multiple = clauses.count > 1
        // The trained picker reads the request first, when it is installed. Several clauses go to the on-device
        // planner whatever the picker's multi score: one pick would drop all but one step.
        if let picker, decider is EverydayDecider {
            if multiple && first?.routeHead == nil {
                if await brainTakes() { return escalate("live") }
                if let localPlanner, let planned = await planClauses(goal, clauses, picker, localPlanner, mine, dry, mark) { return planned }
                if hardPlanner != nil, first != nil { return escalate("plan_empty") }
            } else if let first, let picked = await pickFirst(goal, picker, first, mine, dry, input, mark) {
                return picked
            }
        }
        // A later hosted clause must never receive an earlier literal through wholeGoal.
        var progress = Progress(goal: multiple ? goal : nil)
        if multiple, decider is EverydayDecider {
            let redacted = clauses.map { BrowserEditWorkflow.match($0) == nil && PIMWorkflow.parse($0) == nil && SystemWorkflow.match($0) == nil ? $0 : "[local action]" }
            if redacted != clauses { progress.goal = redacted.joined(separator: " then ") }
        }
        var end = End.stuck
        // A planner that is more than the rules may plan the whole request at once.
        if multiple, decider is EverydayDecider, !(planner is RulePlanner), let planned = await planWhole(goal, mine, dry, mark) { return planned }
        let sequence = multiple ? clauses : [goal]
        for (index, clause) in sequence.enumerated() {
            guard mine == epoch, !Task.isCancelled else { return .cancelled }
            if let stop = await waitForDestination(clause, mine, mark) { return stop }
            recovery.stage(sequence[index...])
            end = await go(clause, mine, dry, progress.count == 0 ? input : Mono.now(), mark, &progress)
            // A dry run shows each clause in turn: nothing ran, so the next clause has nothing to wait on.
            let shownStep = if dry, case .shown = end { true } else { false }
            guard end == .done || end == .alreadyOpen || shownStep else { return end }
            if mine == epoch { recovery.stage(sequence[(index + 1)...]) }
        }
        return progress.count > 0 ? .done : end
    }

    /// Return after typing into a search, address, chat or message field, when the words search, go, send or ask:
    /// the Enter is implied ("go to github dot com", "ask it what's new"). Sends go at once, as the user asked.
    nonisolated static func entersTypedText(_ raw: String, typed: Bool, field: FocusedField?) -> Bool {
        guard typed, let field, !field.secure else { return false }
        let verbs: Set<String> = ["search", "go", "send", "ask", "message", "reply", "chat", "visit", "open"]
        guard !Set(StepCandidates.tokens(raw)).isDisjoint(with: verbs) else { return false }
        let kinds = ["search", "address", "url", "location", "chat", "message", "reply", "ask", "prompt"]
        let names = [field.role, field.label ?? "", field.placeholder ?? ""].map { $0.lowercased() }
        return field.role == "AXSearchField" || names.contains { name in kinds.contains { name.contains($0) } }
    }

    /// How `go` takes its words: routed as usual, or as one step of a plan.
    private enum StepMode {
        case route
        /// Run this catalog workflow through the registries, with what the steps before it verified.
        case workflow(PlanStep, PlanReferences)
        /// The words say the step; the route that takes them runs it. `tier` names that route for the timeline.
        case words(tier: String?)
        /// The picker chose this workflow for the whole request. A registry runs it; where none can, today's path decides.
        case picked(PlanStep)
    }

    private func go(_ raw: String, _ mine: Int, _ dryRun: Bool, _ input: Double, _ mark: Int, _ progress: inout Progress, mode: StepMode = .route) async -> End {
        let spans = Spans.extract(from: raw), now = Mono.now(), id = Ident.make("u")
        let utterance = Utterance(id: id, physicalId: id, revision: 1, rawText: raw, isFinal: true, startedAt: now, updatedAt: now, intentEpoch: mine)
        var last: (action: Action, outcome: ExecutionOutcome, before: Observation, words: String)?
        var shortcut: [SiteShortcuts.Step]?
        // Repeated snapshots within this clause cannot replay an action or overlapping text.
        var acted: Set<String> = []
        var typed: [Range<Int>] = []
        var localOnly = false, directInput = false
        let shownStart = shown.count
        var changed = false, steps = 0, waits = 0, emptyLooks = 0, waitedForText = false
        var trigger = Trigger(kind: .request, at: now), previous: Observation?, noticed: Double?, ended: Double?

        // A plan's workflow step is that workflow alone: the rest of the request's words open and close nothing.
        let workflowStep = switch mode { case .workflow, .picked: true; default: false }
        let picked = if case .picked = mode { true } else { false }

        if decider is EverydayDecider, !workflowStep, let flow = SystemWorkflow.match(raw) {
            let timeline = RequestTimeline.current
            timeline?.mark(.walkStart)
            let seen = await perception.observeApp(await app())
            timeline?.mark(.walkEnd)
            guard !seen.unavailable, flow == .lock || !seen.blackedOut, seen.app.bundleId != Config.lockScreenBundleId else {
                return because("system_unavailable", .unreadable(app: seen.app.name))
            }
            let candidate = flow.candidate(on: seen)
            if let speech = SpeechTiming.current, !(await speech.waitIfNeeded(for: candidate)) { return .cancelled }
            guard await isCurrent(mine, mark) else { return .cancelled }
            guard progress.count < min(12, limits.steps) else { return because("step_limit", .tooManySteps) }
            timeline?.mark(.decisionStart); timeline?.mark(.decisionEnd)
            timeline?.decided(tier: "local_shortcut")
            let outcome = await run(Pick(candidate: candidate, span: nil, riskHigh: false, unsure: false,
                                         observation: seen, mark: mark, trigger: trigger))
            timeline?.stepRan()
            guard mine == epoch, !Task.isCancelled else { return .cancelled }
            guard outcome.result.status == .acknowledged else {
                return because("workflow_failed:" + flow.id, .failed(outcome.result.detail))
            }
            if dryRun {
                shown.append((candidate.action, candidate.plainWords))
                return .shown(shown.map(\.words))
            }
            if outcome.verification.outcome == .unknown, flow == .close { return .notChecked }
            guard outcome.verification.outcome == .verified else { return because("workflow_unverified:" + flow.id, .unchanged) }
            if flow == .battery { notice(outcome.result.detail) }
            timeline?.changed(by: "verify", at: Mono.now())
            progress.count += 1
            progress.results.append(flow.id + " verified")
            return .done
        }

        if decider is EverydayDecider, !workflowStep, let match = PIMWorkflow.parse(raw) {
            let timeline = RequestTimeline.current
            timeline?.mark(.decisionStart)
            timeline?.decided(tier: "local_shortcut")
            guard let flow = PIMWorkflow(id: match.id, slots: match.slots) else {
                return because(match.id + ":invalid_slots", .failed("I couldn’t resolve the details of that request."))
            }
            timeline?.mark(.decisionEnd)
            let seen = await perception.observeApp(await app())
            guard !seen.unavailable, !seen.blackedOut, seen.app.bundleId != Config.lockScreenBundleId else {
                return because(match.id + ":unavailable", .failed("The app is unavailable."))
            }
            let candidate = flow.candidate(on: seen)
            if let speech = SpeechTiming.current, !(await speech.waitIfNeeded(for: candidate)) { return .cancelled }
            guard await isCurrent(mine, mark) else { return .cancelled }
            guard progress.count < min(12, limits.steps) else { return because("step_limit", .tooManySteps) }
            let outcome = await run(Pick(candidate: candidate, span: nil, riskHigh: false, unsure: false,
                                         observation: seen, mark: mark, trigger: trigger))
            timeline?.stepRan()
            guard mine == epoch, !Task.isCancelled else { return .cancelled }
            guard outcome.result.status == .acknowledged else {
                return because(match.id + ":failed", .failed(outcome.result.detail))
            }
            if dryRun {
                shown.append((candidate.action, candidate.plainWords))
                return .shown(shown.map(\.words))
            }
            if outcome.verification.outcome == .unknown { return .notChecked }
            guard outcome.verification.outcome == .verified else {
                return because(match.id + ":unverified", .failed("I couldn’t verify the result."))
            }
            timeline?.changed(by: "verify", at: Mono.now())
            progress.count += 1
            progress.results.append(match.id + " verified")
            return .done
        }

        let workflow = decider is EverydayDecider && !workflowStep ? BrowserEditWorkflow.match(raw) : nil
        var opening: Action?
        if decider is EverydayDecider, !workflowStep {
            opening = StepCandidates.openRequest(raw, apps: apps)
            if let name = StepCandidates.folderName(raw), opening == nil || name == "applications",
               let places = perception as? any FinderResolving, await places.hasFolder(name) {
                opening = .openFolder(name: name)
            }
        }
        let closing = !workflowStep && ["close", "quit"].contains(StepCandidates.tokens(SpokenCommand.shortcut(raw)).first ?? "")
        // The router's plan: catalog workflows run through `workflows`, one step per look.
        var routeTried = false, routerTier: String?, plan: [PlanStep] = [], routedStep = false
        var refs = PlanReferences()
        switch mode {
        case .route: break
        case .workflow(let step, let verified): routeTried = true; routerTier = "plan_workflow"; plan = [step]; refs = verified
        case .words(let tier): routeTried = true; routerTier = tier
        case .picked(let step): routeTried = true; routerTier = "picker"; plan = [step]
        }
        let planStep = plan.first != nil && !picked
        // A tab command said away from a browser goes to the browser used last, brought forward first. With none
        // running, "new tab" opens the default browser and anything else fails in one line: never an app's close or quit.
        var browserShown = false
        if let workflow, workflow.followsBrowser {
            let here = await perception.observeApp(await app())
            // Back and forward stay in the front app when it has its own (Finder's Go › Back).
            let own: String? = switch workflow {
            case .back, .forward: workflow.supports(here.app) ? nil : await perception.menuPath(titled: workflow == .back ? "Back" : "Forward", in: here.app)
            default: nil
            }
            if let own {
                guard await isCurrent(mine, mark) else { return .cancelled }
                let candidate = Candidate(id: "c01", snapshotId: here.snapshotId, action: .menuItem(id: workflow.id, path: own),
                                          expectedPostcondition: "menu command ran: window, focus, or value changed")
                let timeline = RequestTimeline.current
                timeline?.decided(tier: "local_shortcut")
                let outcome = await run(Pick(candidate: candidate, span: nil, riskHigh: false, unsure: false, observation: here, mark: mark, trigger: trigger))
                timeline?.stepRan()
                if !dryRun, miss != nil { return .unchanged }
                guard mine == epoch, !Task.isCancelled else { return .cancelled }
                guard outcome.result.status == .acknowledged else { return because("own_menu:" + workflow.id, .failed(outcome.result.detail)) }
                if dryRun {
                    shown.append((candidate.action, candidate.plainWords))
                    return .shown(shown.map(\.words))
                }
                progress.count += 1
                return .done
            }
            if !workflow.supports(here.app) {
                guard let target = await perception.browser(), target.running || workflow == .newTab else {
                    return because("browser_none:" + workflow.id, .failed("No browser is open."))
                }
                guard await isCurrent(mine, mark) else { return .cancelled }
                let candidate = Candidate(id: "c01", snapshotId: here.snapshotId, action: .openApp(bundleId: target.app.bundleId, name: target.app.name),
                                          expectedPostcondition: "frontmost app is \(target.app.bundleId)")
                // A dry run that already showed this browser opening is, by now, in it.
                if dryRun, shown.contains(where: { $0.action == candidate.action }) { browserShown = true } else {
                    let timeline = RequestTimeline.current
                    timeline?.decided(tier: "local_shortcut")
                    let outcome = await run(Pick(candidate: candidate, span: nil, riskHigh: false, unsure: false, observation: here, mark: mark, trigger: trigger))
                    timeline?.stepRan()
                    if !dryRun, miss != nil { return .unchanged }
                    guard mine == epoch, !Task.isCancelled else { return .cancelled }
                    guard outcome.result.status == .acknowledged else { return because("browser_open:" + workflow.id, .failed(outcome.result.detail)) }
                    if dryRun {
                        shown.append((candidate.action, candidate.plainWords))
                        browserShown = true
                        if !target.running { return .shown(shown.map(\.words)) }
                    } else {
                        progress.count += 1
                        // A browser that was not running opens on a fresh window: that is the new tab.
                        if !target.running { return .done }
                }
                }
            }
        }
        var since = input
        while true {
            if let stop = await waitForDestination(workflow?.label, mine, mark) { return stop }
            let attempt = decider.capabilities.hosted ? HostedStep(input: since) : nil
            guard await isCurrent(mine, mark) else { return .cancelled }
            let front = await app()
            let timeline = RequestTimeline.current
            timeline?.mark(.walkStart)
            stage(last == nil ? "Looking…" : "Checking…")
            let seen: Observation
            var appOnly: Observation?
            if let workflow, last == nil {
                let identity = await perception.observeApp(front)
                if workflow.supports(identity.app) { appOnly = identity }
                // A just-created note can expose its title before the caret gets there.
                if case .type = workflow, progress.count > 0, identity.app.bundleId == "com.apple.Notes" { appOnly = nil }
            }
            if appOnly == nil, last == nil, opening != nil || closing {
                let identity = await perception.observeApp(front)
                if opening != nil || StepCandidates.closeTarget(raw, apps: apps, screen: identity) != nil {
                    appOnly = identity
                }
            }
            if let appOnly {
                seen = appOnly
            } else {
                if previous == nil, progress.count == 0 { await perception.prepareFirstLook(app: front) }
                else { await perception.invalidate() }
                seen = await PageRead.$request.withValue(raw) { await perception.observe(app: front) }
            }
            timeline?.mark(.walkEnd)
            lastSeen = seen
            guard mine == epoch, !Task.isCancelled else { return .cancelled }
            // An empty look is never put to the decider.
            if seen.unavailable { return await isCurrent(mine, mark) ? because("app_unavailable", .unreadable(app: seen.app.name)) : .cancelled }
            guard seen.app.bundleId != Config.lockScreenBundleId else { return because("protected:lock_screen", .unreadable(app: seen.app.name)) }
            if let workflow, last == nil, workflow.followsBrowser, !workflow.supports(seen.app) {
                guard browserShown else { return because("browser_not_front:" + workflow.id, .failed("The browser didn’t come forward.")) }
                let step = workflow.candidate(on: seen)
                shown.append((step.action, step.plainWords))
                return .shown(shown.map(\.words))
            }
            if let workflow, last == nil, workflow.supports(seen.app) {
                var candidate = workflow.candidate(on: seen)
                var span: Range<Int>?
                if case .type(let text) = workflow, progress.count > 0, seen.app.bundleId == "com.apple.Notes",
                   seen.focusedField == nil, let range = spans.payload(text: text)?.range {
                    let fields = StepCandidates.build(from: seen, words: raw, spans: spans).filter {
                        $0.action == .typeText(text: text) && $0.targetElementId != nil
                    }
                    if fields.count == 1 { candidate = fields[0]; span = range }
                }
                if let speech = SpeechTiming.current, !(await speech.waitIfNeeded(for: candidate)) { return .cancelled }
                guard await isCurrent(mine, mark) else { return .cancelled }
                guard progress.count < min(12, limits.steps) else { return because("step_limit", .tooManySteps) }
                timeline?.mark(.decisionStart); timeline?.mark(.decisionEnd)
                timeline?.decided(tier: "local_shortcut")
                let outcome = await run(Pick(candidate: candidate, span: span, riskHigh: false, unsure: false,
                                             observation: seen, mark: mark, trigger: trigger))
                timeline?.stepRan()
                if !dryRun, miss != nil { return .unchanged }
                guard mine == epoch, !Task.isCancelled else { return .cancelled }
                guard outcome.result.status == .acknowledged else {
                    return because("workflow_failed:" + workflow.id, .failed(outcome.result.detail))
                }
                if dryRun {
                    shown.append((candidate.action, candidate.plainWords))
                    return .shown(shown.map(\.words))
                }
                if case .typeText(let text, _) = candidate.action, outcome.verification.outcome == .unknown {
                    await perception.invalidate()
                    let after = await perception.observe(app: seen.app)
                    guard await isCurrent(mine, mark) else { return .cancelled }
                    guard after.focusedField?.valuePreview == text else { return because("note_text_unverified", .unchanged) }
                } else if outcome.verification.outcome == .unknown {
                    switch workflow {
                    case .button, .link: return .notChecked
                    default: break
                    }
                    progress.count += 1
                    progress.results.append(workflow.id + " not checked")
                    return .done
                } else if outcome.verification.outcome != .verified {
                    return because("workflow_unverified:" + workflow.id, .unchanged)
                }
                timeline?.changed(by: "verify", at: Mono.now())
                progress.count += 1
                progress.results.append(workflow.id + " verified")
                return .done
            }
            if seen.localOnly {
                localOnly = true
                progress.goal = progress.goal?.replacingOccurrences(of: raw, with: "[local action]")
            }
            if let noticed { trigger = Trigger(kind: .screen, at: noticed) }
            else if let previous { trigger = Trigger(kind: previous.sameScreen(as: seen) ? .look : .screen, at: seen.takenAt) }
            previous = seen; noticed = nil
            if let last {
                changed = last.outcome.result.status == .acknowledged && last.outcome.verification.outcome != .failed &&
                    (!last.before.sameScreen(as: seen) || last.outcome.verification.outcome == .verified)
                if case .scroll = last.action, !dryRun, last.outcome.result.status == .acknowledged,
                   last.outcome.verification.outcome != .failed, Self.coversRequest(raw, action: last.action, on: last.before) {
                    return .done
                }
                if directInput { return changed ? .done : because("direct_input_no_change", .unchanged) }
                if shortcut != nil {
                    if !changed {
                        guard waits < limits.waits else { return because("wait_limit:shortcut_no_change", .unchanged) }
                        waits += 1
                        try? await Task.sleep(for: .milliseconds(limits.waitMs))
                        continue
                    }
                    if shortcut?.isEmpty == true { return .done }
                }
                if shortcut == nil, progress.goal != nil, changed || dryRun,
                   Self.coversRequest(raw, action: last.action, on: last.before) { return .done }
            }
            // A verified no-op (for example, scrolling at the end) still needs the usual decision.
            if shortcut == nil, !dryRun, steps == 1, let last, last.outcome.result.status == .acknowledged,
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

            if !routeTried, last == nil, decider is EverydayDecider {
                routeTried = true
                switch await routeFirst(raw, on: seen, opening: opening) {
                case .none: break
                case .older(let tier): routerTier = tier
                case .single(let tier, let step): routerTier = tier; plan = [step]
                case .plan(let route, let feed):
                    guard await isCurrent(mine, mark) else { return .cancelled }
                    return await runPlan(raw, route: route, feed: feed, mine, dryRun, mark, already: progress.count)
                }
                guard await isCurrent(mine, mark) else { return .cancelled }
            }
            var routed: Candidate?
            if let step = plan.first {
                // Not here, on this look: a miss the plan may get past with one more look or a new plan.
                guard let made = workflows.candidate(id: step.id, slots: step.slots, refs: refs, on: seen) else {
                    return because("workflow_unavailable:\(step.id)", planStep ? .unchanged : .failed("SpaceWalk couldn’t do that here."))
                }
                routed = made
                routed?.id = "c01"
                routed?.snapshotId = seen.snapshotId
            }
            if routed == nil, appOnly == nil, steps == 0, waits == 0, decider is EverydayDecider {
                shortcut = SiteShortcuts.plan(raw, host: seen.pageHost)
                if progress.sortedVideos, case .target(.video)? = shortcut?.first {
                    shortcut = [.target(.video(sorted: true))]
                }
                progress.sortedVideos = false
                if case .target? = shortcut?.first, !(perception is any SiteResolving) { shortcut = nil }
            }
            if let plan = shortcut, case .target(.videos)? = plan.first,
               seen.pageHost == "youtube.com", seen.elements.contains(where: { $0.text == "Popular" && ["radio", "button"].contains($0.role) }) {
                shortcut?.removeFirst()
            }
            let candidates: [Candidate]
            if let opening, case .openFolder = opening {
                candidates = [Candidate(id: "c01", snapshotId: seen.snapshotId, action: opening,
                                        expectedPostcondition: "Finder opens the folder")]
            } else if let opening, case .openApp(let bundle, _) = opening {
                candidates = [Candidate(id: "c01", snapshotId: seen.snapshotId, action: opening,
                                        expectedPostcondition: "frontmost app is \(bundle)")]
            } else if let routed {
                candidates = [routed]
            } else if let next = shortcut?.first {
                candidates = await next.candidate(on: seen, using: perception).map { [$0] } ?? []
            } else {
                candidates = StepCandidates.build(from: seen, words: raw, spans: spans, apps: apps)
            }
            var batch = DecisionBatch(snapshotId: seen.snapshotId, intentEpoch: mine, utterance: utterance, customInstructions: customInstructions, observation: seen,
                                      candidates: candidates, spans: spans,
                                      lastResult: last?.outcome.result, lastStep: last?.words, lastVerification: last?.outcome.verification)
            batch.wholeGoal = progress.goal
            if progress.goal != nil { batch.recentResults = Array(progress.results.suffix(3)) }
            if localOnly, last == nil, opening == nil, shortcut == nil, routed == nil,
               let pick = StepCandidates.localInput(raw, on: seen, spans: spans, candidates: batch.candidates) {
                let span = pick.payload.flatMap { spans.payload(text: $0)?.range }
                if let speech = SpeechTiming.current, !(await speech.waitIfNeeded(for: pick)) { return .cancelled }
                guard await isCurrent(mine, mark) else { return .cancelled }
                guard progress.count < min(12, limits.steps) else { return because("step_limit:\(min(12, limits.steps))", .tooManySteps) }
                timeline?.mark(.decisionStart); timeline?.mark(.decisionEnd)
                timeline?.decided(tier: routerTier ?? "local_shortcut")
                let outcome = await run(Pick(candidate: pick, span: span, riskHigh: false, unsure: false, observation: seen,
                                             mark: mark, trigger: trigger, lastStepEnded: ended))
                timeline?.stepRan()
                if !dryRun, miss != nil { return .unchanged }
                if outcome.verification.outcome == .verified { timeline?.changed(by: "verify", at: Mono.now()) }
                if outcome.result.status == .failed { return because("step_failed", .failed(outcome.result.detail)) }
                guard mine == epoch else { return .cancelled }
                progress.count += 1
                if dryRun {
                    shown.append((pick.action, pick.plainWords))
                    return .shown(shown.map(\.words))
                }
                guard progress.goal != nil else { return .done }
                progress.results.append("\(pick.action.kind): \(outcome.result.status.rawValue)")
                directInput = true
                last = (pick.action, outcome, seen, pick.action.kind)
                noticed = await settle(from: nil, mine)
                if let noticed { timeline?.changed(by: "screen", at: noticed) }
                continue
            }
            if batch.candidates.isEmpty, let target = StepCandidates.closeTarget(raw, apps: apps, screen: seen) {
                guard await isCurrent(mine, mark) else { return .cancelled }
                switch target {
                case .unavailable(let reason): return because("close_unavailable", .closeUnavailable(reason))
                case .app(let app):
                    // Protected targets are never offered. Ask the gate for its refusal locally.
                    let candidate = StepCandidates.quitCandidate(app, on: seen)
                    let request = GateRequest(action: .delegate(candidate), app: seen.app)
                    if case .deny(let reason) = LockedListGate.judge(request) { return because("close_gate_denied", .closeUnavailable(reason)) }
                    return because("close_not_offered", .closeUnavailable("SpaceWalk can’t close that app."))
                }
            }
            // Nothing to offer inside a blocked app. Asked anyway, the decider called it done.
            if last == nil, seen.unreadable, batch.candidates.isEmpty { return await isCurrent(mine, mark) ? because("protected:blocked_app", .blocked(app: seen.app.name)) : .cancelled }
            // Taken while the decider thinks, so it costs the step nothing.
            let needsFingerprint = appOnly == nil
            async let before = needsFingerprint && limits.settleMs > 0 ? perception.fingerprint(app: front) : nil
            let answer: StepDecisions
            guard SpeechTiming.current?.cancelled != true else { return .cancelled }
            defer { attempt?.record(in: log) }
            timeline?.mark(.decisionStart)
            var tier = routerTier ?? "local_shortcut"
            routedStep = routed != nil
            if opening != nil || shortcut != nil || routed != nil {
                answer = EverydayDecider.local(candidates.first.map { .candidate(id: $0.id) } ?? .wait, batch)
            } else if let local = StepCandidates.localClose(batch) {
                answer = local
            } else if localOnly {
                // A local shortcut may change focus. Keep the entire clause off the hosted path.
                guard decider is EverydayDecider, let local = EverydayDecider.localDecision(batch) else {
                    log?.log("local_no_match", ["blackout": .bool(seen.blackedOut), "restricted_app": .bool(seen.unreadable)])
                    return because("protected:\(seen.protectedFlag ?? "earlier_step"):no_local_match", .unreadable(app: seen.app.name))
                }
                answer = local
            } else if macOnly {
                guard let local = EverydayDecider.localDecision(batch) else { return unmatched() }
                answer = local
            } else if decider is EverydayDecider, await brainTakes(), let local = EverydayDecider.localDecision(batch) {
                answer = local
            } else if await brainTakes() {
                // No rule on this Mac takes these words: the live brain does, and not the model that decides one step at a time.
                guard await isCurrent(mine, mark) else { return .cancelled }
                return escalate("live")
            } else {
                if trigger.kind == .request {
                    batch.observation.recentlyOnScreen = await perception.recentScreen(for: raw)
                    guard mine == epoch else { return .cancelled }
                }
                // Named only when a model is asked: a local answer is there before the name could be read.
                stage("Deciding…")
                do {
                    if let attempt {
                        let call = Task { [decider, batch] in try await attempt.decide(decider, batch) }
                        pending = call
                        defer { if mine == epoch { pending = nil } }
                        answer = try await withTaskCancellationHandler { try await call.value } onCancel: { call.cancel() }
                    } else {
                        answer = try await HostedStep.$localStep.withValue(true) { try await decider.decide(batch) }
                    }
                    // The everyday shortcuts answer as "local"; anything else is the model behind them.
                    if answer.backend != "local" { tier = (attempt == nil ? "local_decider:" : "hosted:") + answer.backend }
                } catch {
                    timeline?.mark(.decisionEnd)
                    timeline?.decided(tier: (attempt == nil ? "local_decider:" : "hosted:") + decider.name)
                    guard await isCurrent(mine, mark), SpeechTiming.current?.cancelled != true else { return .cancelled }
                    let kind = switch error as? DeciderError {
                    case .unavailable: "unavailable"
                    case .timedOut(let ms): "timeout:\(ms)"
                    case .malformed: "malformed"
                    case .cancelled: "cancelled"
                    case nil: "other"
                    }
                    if case DeciderError.malformed = error { return because("malformed_answer", .undecided) }
                    return because((attempt == nil ? "local_decider_" : "hosted_") + kind, attempt == nil ? .undecided : .tooSlow)
                }
            }
            timeline?.mark(.decisionEnd)
            timeline?.decided(tier: tier)
            guard await isCurrent(mine, mark) else { return .cancelled }
            guard SpeechTiming.current?.cancelled != true else { return .cancelled }
            guard answer.isConsistent(with: batch) else { return because("inconsistent_answer", .undecided) }
            // Hold-to-talk and typed words are addressed to SpaceWalk: only Always on hears talk that is not for it.
            guard answer.forMe.value || (timeline.map { $0.source != .handsFree } ?? false) else {
                return because(String(format: "not_for_me:%.2f", answer.forMe.p), .notForMe)
            }
            if last != nil, answer.taskDone.value || answer.action == .done { return changed ? .done : because("done_without_change", .unchanged) }
            // Before any step "done" is a guess, and it ended requests nobody had started. Only a site that is
            // in front already needs no step.
            if last == nil, answer.taskDone.value || answer.action == .done, Self.isAlreadyOpen(answer.action, batch) { return .alreadyOpen }

            switch answer.action {
            case .done: return because("done_before_any_step", .unchanged)
            case .askVision:
                // It may be on the screen and not in the list, with its text still being read. Once per step.
                guard !waitedForText else { return because("ask_vision:twice", .needsVision) }
                waitedForText = true
                let end = Mono.now() + Self.textWaitS
                var text = await perception.screenText()
                while text == .pending, Mono.now() < end {
                    try? await Task.sleep(for: .milliseconds(50))
                    guard await isCurrent(mine, mark) else { return .cancelled }
                    text = await perception.screenText()
                }
                guard text == .new else { return await isCurrent(mine, mark) ? because("ask_vision:no_new_text", .needsVision) : .cancelled }
            case .wait:
                waits += 1
                guard waits <= limits.waits else {
                    if case .target(let target)? = shortcut?.first { return because("wait_limit:\(limits.waits):target_missing", .missingTarget(target.name)) }
                    return because("wait_limit:\(limits.waits)", .stuck)
                }
                try? await Task.sleep(for: .milliseconds(limits.waitMs))
            case .candidate(let id):
                guard answer.actionP >= Self.confidenceFloor else { return because(String(format: "low_confidence:%.2f", answer.actionP), .undecided) }
                guard var pick = batch.candidates.first(where: { $0.id == id }) else { return because("no_candidate", .stuck) }
                if shortcut == nil, !routedStep, case .clickElement = pick.action, let label = pick.label, !StepCandidates.authorized(label, by: raw) { return because("click_not_in_words", .stuck) }
                if case .pressEnter = pick.action, Set(StepCandidates.tokens(raw)).isDisjoint(with: ["enter", "return", "send", "submit", "search", "find", "google", "look", "play"]),
                   !Self.entersTypedText(raw, typed: last?.action.types == true, field: seen.focusedField ?? last?.before.focusedField) {
                    return because("enter_not_in_words", .stuck)
                }
                let span = spans.payload(text: answer.textSpan ?? pick.payload ?? "")
                if case .typeText(_, let placement) = pick.action {
                    guard let span else { return because("no_text_span", .stuck) }
                    pick.action = .typeText(text: span.text, placement: placement)
                    pick.payload = span.text
                }
                if let last, last.action == pick.action, !pick.action.repeatable, last.before.sameScreen(as: seen) { return because("same_action_same_screen", .stuck) }
                if dryRun, shown.dropFirst(shownStart).contains(where: { $0.action == pick.action }) { return because("dry_run_repeat", .stuck) }
                let key = Self.key(pick, on: seen), range = pick.action.types ? span?.range : nil
                if let key, acted.contains(key) { return because("repeat_action", .repeated) }
                if let range, let before = typed.first(where: { $0.overlaps(range) }) {
                    // The words are in and nothing was asked for after them: there is nothing left to do.
                    if let last, last.action.types, changed, last.outcome.verification.outcome != .failed, Self.nothingAfter(before, in: raw) { return .done }
                    return because("repeat_text", .repeated)
                }
                guard progress.count < min(12, limits.steps) else { return because("step_limit:\(min(12, limits.steps))", .tooManySteps) }
                if let speech = SpeechTiming.current {
                    guard await speech.waitIfNeeded(for: pick), await isCurrent(mine, mark) else { return .cancelled }
                }
                guard !Task.isCancelled else { return .cancelled }
                let selection = Pick(candidate: pick, span: span?.range, riskHigh: answer.risk.level >= .high, unsure: false, observation: seen, mark: mark, trigger: trigger, lastStepEnded: ended)
                let outcome = await HostedStep.$current.withValue(dryRun ? nil : attempt) { await run(selection) }
                progress.count += 1
                steps += 1; waits = 0; emptyLooks = 0; waitedForText = false
                ended = Mono.now()
                timeline?.stepRan()
                if !dryRun, miss != nil { return .unchanged }
                if !dryRun, outcome.verification.outcome == .verified, let ended { timeline?.changed(by: "verify", at: ended) }
                guard mine == epoch else { return .cancelled }
                let unverified = outcome.verification.outcome == .failed ? "verification_failed:\(outcome.verification.evidence.rawValue)" : "step_\(outcome.result.status.rawValue)"
                // A No from the user, a refusal and a failure all end the request: none is retried.
                if outcome.result.status == .failed { return because(unverified, .failed(outcome.result.detail)) }
                let description = localOnly ? pick.action.kind : DeciderPromptBuilder.stepText(pick, rows: DeciderPromptBuilder.repeatedControls(in: seen))
                progress.results.append("\(description): \(outcome.result.status.rawValue) (\(outcome.verification.outcome.rawValue))")
                if !dryRun, progress.goal != nil,
                   outcome.verification.outcome == .failed || outcome.result.status != .acknowledged { return because(unverified, .unchanged) }
                if !dryRun, outcome.verification.outcome == .unknown {
                    switch pick.action {
                    case .workflow(.button), .workflow(.link), .systemWorkflow(.close): return .notChecked
                    default: break
                    }
                }
                if routedStep {
                    if dryRun {
                        shown.append((pick.action, pick.plainWords))
                        return .shown(shown.map(\.words))
                    }
                    // It ran and its check did not hold: a miss, for the plan to try again. A refusal ended it above.
                    guard outcome.result.status == .acknowledged, outcome.verification.outcome != .failed else {
                        return because(unverified, planStep ? .unchanged : .failed(outcome.result.detail))
                    }
                    plan.removeFirst()
                    if plan.isEmpty { return .done }
                }
                if shortcut != nil {
                    if dryRun {
                        shown.append((pick.action, pick.plainWords))
                        // The targets after it belong to pages a dry run does not load: listed in words.
                        for case .target(let target) in (shortcut ?? []).dropFirst() {
                            shown.append((.clickElement(elementId: "dry-run"), target.step))
                        }
                        return .shown(shown.map(\.words))
                    }
                    guard outcome.result.status == .acknowledged, outcome.verification.outcome != .failed else {
                        return because(unverified, .failed(outcome.result.detail))
                    }
                    if case .target(.popular)? = shortcut?.first { progress.sortedVideos = true }
                    shortcut?.removeFirst()
                    // The executor already checked the loaded URL and query.
                    if shortcut?.isEmpty == true, outcome.verification.outcome == .verified { return .done }
                }
                // The executor verified activation or exit. Never send the newly exposed window to a decider.
                if !dryRun, appOnly != nil, pick.action.isAppCommand {
                    guard await isCurrent(mine, mark) else { return .cancelled }
                    if case .openApp = pick.action, outcome.result.status == .acknowledged,
                       outcome.verification.outcome == .unknown { return .done }
                    return outcome.result.status == .acknowledged && outcome.verification.outcome == .verified
                        ? .done : because("app_command_unverified", .failed(outcome.result.detail))
                }
                if let key { acted.insert(key) }
                if let range { typed.append(range) }
                last = (pick.action, outcome, seen, description)
                if dryRun {
                    shown.append((pick.action, pick.plainWords))
                    // An app opened or quit ends its clause, as it does live, so the next clause is shown too.
                    if appOnly != nil, pick.action.isAppCommand { return .shown(shown.map(\.words)) }
                    if pick.action.leavesTheScreen { return because("dry_run_leaves_screen", .stuck) }
                }
                // A second Return, Escape or Back is never caught as a repeat. The field it left and a short quiet
                // must not pass for its result, so these get the whole wait.
                noticed = await settle(from: pick.action.needsFullSettle ? nil : await before, mine)
                if let noticed { timeline?.changed(by: "screen", at: noticed) }
            }
            guard mine == epoch else { return .cancelled }
            if case .candidate = answer.action { since = ended ?? Mono.now() }
            else { since = Mono.now() }
        }
    }
}

extension TypedLoop {
    private enum RouteChoice {
        /// No plan: today's path decides.
        case none
        /// One step that an older route runs from the words. The timeline's tier.
        case older(String)
        /// One registry step, run once on today's path. The timeline's tier and the step.
        case single(String, PlanStep)
        /// A plan for the step runner, still streaming in.
        case plan(Route, PlanFeed)
    }

    /// Routes the request on its first look. A plan whose first step is known goes to the step runner at once; one
    /// step an older route runs (an app, a Finder place, a site shortcut) stays with that route.
    private func routeFirst(_ raw: String, on seen: Observation, opening: Action?) async -> RouteChoice {
        let context = ScreenContext(seen)
        let route = router.route(raw, screen: context, apps: apps)
        let catalog = router.catalog
        let feed = PlanFeed(planner.stream(raw, shortlist: route, screen: ScreenSummary(context)),
                            accept: { route.accepts($0, catalog: catalog, request: raw) }, changed: {})
        let first: PlanStep? = if case .step(let step) = await feed.next(0) { step } else { nil }
        // A first step the registries run starts at once. Any other waits for the plan's next line: alone, it stays with
        // today's path, which takes the user's own words.
        let registry = first.map { workflows.candidate(id: $0.id, slots: $0.slots, on: seen) != nil } ?? false
        var single = false
        // The rules plan all at once, so a lone step is known at once: it runs as it did before plans, with no retry.
        if first != nil, !registry || planner is RulePlanner { single = await feed.next(1) == .end }
        // Ids and scores are ours; slots hold the user's words and stay out of the log.
        log?.log("router", ["ms": .number((route.ms * 10).rounded() / 10), "rule": route.rule.map { .string($0.id) } ?? .null,
                            "top": .string(route.shortlist.prefix(3).map(\.id).joined(separator: ",")),
                            "planner": .string(planner.name), "plan": .string(first?.id ?? "")])
        guard let first else { await feed.finish(invalid: false); return .none }
        let tier = route.rule.map { PlanStep(id: $0.id, slots: $0.slots) == first } == true ? "router_rule" : "router_shortlist"
        if single {
            await feed.finish(invalid: false)
            if WorkflowRegistries.localRoutes.contains(first.id) { return .older(tier) }
            guard registry, !seen.localOnly, opening == nil else { return .none }
            return .single(tier, first)
        }
        // A protected screen keeps today's local path, and an app the words open is opened first.
        guard !seen.localOnly, opening == nil || first.id == "app.open" else { await feed.finish(invalid: false); return .none }
        RequestTimeline.current?.decided(tier: tier)
        return .plan(route, feed)
    }

    private func noMatch() -> End {
        // Room speech is filtered before submission. An accepted command needs a visible result.
        if RequestTimeline.current?.source != .handsFree, RequestTimeline.current?.source != .early, hardPlanner?.brain?.isOn == true, !withoutBrain {
            return escalate("picker_none")
        }
        return unmatched()
    }

    private func unmatched() -> End {
        if macOnly { return .undecided }
        let sentence = withoutBrain ? "Add an OpenAI or Gemini key in Settings for more requests." : "SpaceWalk didn’t find anything it can do for that."
        notice("Failed: " + sentence)
        return because("picker_none", .failed(sentence))
    }

    /// Words an exact local rule takes whole. An unsure picker must not send the screen to a hosted model for these.
    private static func exactLocal(_ goal: String) -> Bool {
        ComposeRequest.match(goal) != nil || SystemWorkflow.match(goal) != nil || PIMWorkflow.parse(goal) != nil
            || BrowserEditWorkflow.match(goal) != nil || SiteShortcuts.video(goal) != nil
    }

    private func hasSecondCommand(_ goal: String) -> Bool {
        let verbs = "open|launch|start|close|quit|switch|go|show|find|search|google|look|play|pause|resume|stop|skip|click|press|tap|select|choose|pick"
            + "|check|type|enter|write|draft|compose|send|text|tell|message|email|mail|slack|reply|forward|call|ask|remind|add|create|make|set|turn"
            + "|put|take|record|capture|lock|sleep|mute|unmute|dim|raise|lower|move|copy|paste|cut|save|delete|remove|rename|download|book|schedule"
            + "|summari[sz]e|read|translate|fill|scroll|hide|minimi[sz]e|restart|print|share|attach|upload"
        let second = #"(?i)(?:\b(?:and|then|also|plus|before|after|while)\b|[,;.!?])\s+(?:(?:and|then|also|that|please|now|just|can you|could you)\s+)*(?:"# + verbs + #")\b"#
        return SpokenCommand.shortcut(goal).range(of: second, options: .regularExpression) != nil
    }

    /// Validate every clause before starting the first. Keep dictated bodies intact.
    private func localSequence(_ goal: String) -> [String]? {
        guard !router.keepsWhole(goal) else { return nil }
        var parts = Questions.goalClauses(goal, preservingPIM: true)
        guard !parts.isEmpty, parts.count <= min(12, limits.steps) else { return nil }
        for i in parts.indices {
            let part = parts[i]
            guard RequestGuard.inspect(part) == .proceed else { return nil }
            if parts.count > 1, wholeLocal(part) || Playback.title(part) != nil { continue }
            // A trailing determiner is an unfinished query, not an exact step.
            guard !hasSecondCommand(part),
                  part.range(of: #"(?i)\b(?:a|an|the|my|your|our|their)[.!?, ]*$"#, options: .regularExpression) == nil else { return nil }
            // An unqualified question uses the default search site. Leave searches
            // with a location, account or app to the existing scoped routes.
            if let intro = part.range(of: #"(?i)^search for (?=(?:what|why|how|where|when|who|which)\s)"#, options: .regularExpression),
               part.range(of: #"(?i)\b(?:in|on|within|using|from|my|me|our)\b"#, options: .regularExpression) == nil {
                parts[i] = "search \(Config.defaultSearchSite) for " + part[intro.upperBound...]
            }
            // Only an explicit search is an exact site step. A search followed by a
            // target or a second command still needs its original site plan.
            guard parts[i].range(of: #"(?i)^(?:google (?!docs?\b|drive\b|chrome\b|sheets?\b|maps\b|calendar\b|mail\b)|search )"#, options: .regularExpression) != nil,
                  let steps = SiteShortcuts.plan(parts[i], host: nil), steps.count == 1,
                  case .search = steps.first else { return nil }
        }
        return parts
    }

    private func runLocal(_ parts: [String], _ mine: Int, _ dry: Bool, _ input: Double, _ mark: Int) async -> End {
        var progress = Progress()
        var end = End.stuck
        for (index, part) in parts.enumerated() {
            guard await isCurrent(mine, mark) else { return .cancelled }
            if let stop = await waitForDestination(part, mine, mark) { return stop }
            recovery.stage(parts[index...])
            if let title = Playback.title(part) {
                end = await play(title, mine, dry, Mono.now(), mark)
            } else if MailRoute.takesWhole(part), let route = MailRoute.match(part) {
                end = await mail(route, part, mine, dry, mark)
            } else {
                end = await go(part, mine, dry, progress.count == 0 ? input : Mono.now(), mark, &progress,
                               mode: .words(tier: "local_shortcut"))
            }
            if dry, case .shown = end { continue }
            guard end == .done || end == .alreadyOpen else { return end }
            if mine == epoch { recovery.stage(parts[(index + 1)...]) }
        }
        return end
    }

    /// A single local action may be phrased in any language supported by the picker.
    /// Never send a low-confidence decision through the local planner.
    private func basic(_ goal: String, _ mine: Int, _ dry: Bool, _ input: Double, _ mark: Int) async -> End? {
        let words = StepCandidates.tokens(SpokenCommand.shortcut(goal))
        if Playback.withdrawn(words) || words == ["stop"] { return .cancelled }
        if decider is EverydayDecider, !hasSecondCommand(goal), RequestGuard.inspect(goal) == .proceed,
           let verb = words.first, ["click", "tap", "press", "type"].contains(verb), words.count > 1 {
            let seen = await perception.observe(app: await app())
            guard await isCurrent(mine, mark), !seen.unavailable, !seen.localOnly else { return nil }
            macOnly = true
            if verb == "type" {
                let text = Transcript.tokens(SpokenCommand.shortcut(goal)).dropFirst().joined(separator: " ")
                guard let field = seen.focusedField, !field.secure, LockedListGate.isTextEntry(field),
                      let (span, payload) = BrainHands.spoken(text, in: goal) else { return nil }
                let type = Candidate(id: "local_dictation", snapshotId: seen.snapshotId, action: .typeText(text: payload),
                                     payload: payload, expectedPostcondition: "field changed")
                return await localStep(type, on: seen, span: span, tier: "local_shortcut", steps: ["Type"], mine, dry, mark)
            }
            let name = words.dropFirst().joined(separator: " ")
            let hits = seen.elements.filter {
                !$0.secure && !$0.isRecognisedText && ["button", "link", "tab", "menuitem"].contains($0.role.lowercased())
                    && BrainHands.fold($0.text) == name
            }
            let menus = seen.menus.filter { BrainHands.fold($0.path.components(separatedBy: " › ").last ?? "") == name }
            let candidate: Candidate?
            if seen.truncated || hits.count + menus.count != 1 { candidate = nil }
            else if let hit = hits.first {
                candidate = hit.hasTwin == true ? nil
                    : Candidate(id: "local_press", snapshotId: seen.snapshotId, action: .clickElement(elementId: hit.id),
                                targetElementId: hit.id, expectedPostcondition: "verified screen change", label: hit.text)
            } else {
                candidate = menus.first.map {
                    Candidate(id: "local_menu", snapshotId: seen.snapshotId, action: .menuItem(id: $0.id, path: $0.path),
                              expectedPostcondition: "verified screen change", label: $0.path)
                }
            }
            if let candidate {
                let end = await localStep(candidate, on: seen, tier: "local_shortcut", steps: ["Press"], mine, dry, mark)
                // Sent, but nothing showed that it worked: neither done nor pressed again.
                return end == .done && history.last?.result == "unknown" ? .notChecked : end
            }
            guard verb == "press", hits.isEmpty, menus.isEmpty else { return nil }
            // "press enter" names a key, not a control.
            let key: Action? = switch name {
            case "enter", "return", "enter key", "return key": seen.focusedField?.secure == true ? nil : .pressEnter
            case "escape", "esc", "escape key": .pressEscape
            default: nil
            }
            var press = key.map { Candidate(id: "local_key", snapshotId: seen.snapshotId, action: $0, expectedPostcondition: "the screen changed") }
            // "press space", "press page down": the keys the live model can press too.
            let named = name.replacingOccurrences(of: " ", with: "_")
            if press == nil, let combo = BrainHands.shortcuts[named == "space_bar" ? "space" : named] {
                press = Candidate(id: "local_key", snapshotId: seen.snapshotId, action: .menuItem(id: "shortcut", path: named),
                                  expectedPostcondition: "the screen changed")
                press?.brainInput = .shortcut(combo)
            }
            if let press { return await localStep(press, on: seen, tier: "local_shortcut", steps: ["Press"], mine, dry, mark) }
        }
        guard decider is EverydayDecider, RequestGuard.inspect(goal) == .proceed,
              !hasSecondCommand(goal), Questions.goalClauses(goal, preservingPIM: true).count == 1,
              goal.range(of: #"(?i)\b(what|who|which|why|where|when|how|write|draft|compose|reply|summari[sz]e|translate|likho|selected|highlighted|read|describe|explain|click|tap|fill|type|dictate)\b"#, options: .regularExpression) == nil,
              ComposeRequest.match(goal) == nil else { return nil }
        macOnly = true
        if ["quick", "quite", "clothes", "quit", "close"].contains(words.first ?? "") {
            return await queue(goal, mine, dry, input, mark)
        }
        if SystemWorkflow.match(goal) != nil || Self.simpleEdit(BrowserEditWorkflow.match(goal))
            || StepCandidates.openRequest(goal, apps: apps) != nil || localSequence(goal)?.count == 1
            || ["play", "pause", "resume", "next track", "previous track"].contains(words.joined(separator: " ")) {
            return await runLocal([goal], mine, dry, input, mark)
        }
        guard let picker, !picker.isLoading else { return nil }
        let said = PickerPolicy.withoutFillers(goal)
        guard let picked = try? picker.pick(said), picked.multi <= PickerPolicy.multiThreshold,
              picked.routeHead == nil || picked.routeHead == .easy,
              case .workflow(let step) = PickerPolicy.decide(picked, schema: picker.schema, catalog: router.catalog,
                                                           resolver: SlotResolver(apps: apps), text: said),
              WritingCatalog.targets[step.id] == nil,
              SystemWorkflow(id: step.id, slots: step.slots) != nil
                || Self.simpleEdit(BrowserEditWorkflow(id: step.id, slots: step.slots))
                || WorkflowRegistries.localRoutes.contains(step.id) else { return nil }
        return await pickFirst(goal, picker, picked, mine, dry, input, mark)
    }

    private static func simpleEdit(_ edit: BrowserEditWorkflow?) -> Bool {
        switch edit {
        case nil, .type, .dictate, .button, .link, .fill: false
        default: true
        }
    }

    private func wholeLocal(_ goal: String) -> Bool {
        if router.keepsWhole(goal) || MailRoute.takesWhole(goal) { return true }
        guard !hasSecondCommand(goal) else { return false }
        if let flow = SystemWorkflow.match(goal) {
            if case .pane(let name) = flow { return SystemWorkflow.settingsPane(named: name) != nil }
            return true
        }
        if let flow = PIMWorkflow.parse(goal) {
            // "add these to my shopping list" names what is on the screen, not the words to save.
            return !flow.slots.values.contains {
                $0.range(of: #"(?i)\b(?:this|that|these|those|here|screen|page|selected|highlighted|clipboard)\b"#, options: .regularExpression) != nil
            }
        }
        if let edit = BrowserEditWorkflow.match(goal) {
            switch edit {
            case .type, .button, .link, .fill: return false
            default: return true
            }
        }
        return StepCandidates.openRequest(goal, apps: apps) != nil
    }

    private func unsure(_ goal: String, _ result: PickerResult) -> End? {
        guard hardPlanner != nil, result.routeHead == nil, !Self.exactLocal(goal) else { return nil }
        let words = PickerPolicy.withoutFillers(goal)
        let tokens = words.split(separator: " ")
        let conditional = words.lowercased().hasPrefix("if ") && tokens.dropFirst().indices.contains {
            SpokenCommand.request(in: tokens[$0...].joined(separator: " ")) != nil
        }
        guard SpokenCommand.request(in: words) != nil || conditional else { return noMatch() }
        return escalate("picker_unsure")
    }

    private func escalate(_ reason: String) -> End {
        miss = .init(id: "plan", target: nil, result: reason)
        return .unchanged
    }

    /// Whether the live brain can be given this request now. Without a key or a network today's path goes on at once.
    private func brainTakes() async -> Bool {
        guard !macOnly, !withoutBrain, !protected, RequestTimeline.current?.source != .early, let brain = hardPlanner?.brain, brain.isOn else { return false }
        return await brain.ready()
    }

    /// Once accepted, a live request never spills into another planner.
    private func live(_ goal: String, _ planner: HardPlanner, _ mine: Int, _ dry: Bool, _ mark: Int) async -> End? {
        guard let brain = planner.brain, brain.isOn, RequestTimeline.current?.source != .early, !protected else { return nil }
        if let stop = await waitForDestination(nil, mine, mark) { return stop }
        let timeline = RequestTimeline.current, perception = perception, app = app, vision = LiveBrainSettings.vision
        // What the rules on this Mac ran before they handed over. The model gets the whole request, so it is told, and held to it.
        let before = dispatched
        var prior = ran
        if let last = history.last, !last.canFinish {
            prior.append(["attempted": .string(last.id), "result": .string(last.result)])
        }
        let body = BrainBody(goal: goal, dry: dry, limit: 30, apps: apps, ran: prior,
            isCurrent: { await self.isCurrent(mine, mark) }, front: { await planner.front() },
            look: { await perception.invalidate(); return await perception.observe(app: await app()) },
            fingerprint: { await perception.fingerprint(app: await app()) },
            picture: { vision ? await planner.capture($0) : nil },
            voice: { timeline?.source == .hold ? planner.tape?.take() : nil },
            act: { candidate, span, seen, again in
                if await self.ranAlready(candidate, on: seen, before: before, again: again) { return .already }
                if let speech = SpeechTiming.current, !(await speech.waitIfNeeded(for: candidate)) { return .stopped }
                guard await self.isCurrent(mine, mark) else { return .stopped }
                let outcome = await self.run(Pick(candidate: candidate, span: span, riskHigh: false, unsure: false, observation: seen, mark: mark, hard: true))
                timeline?.stepRan()
                if dry, outcome.result.status == .acknowledged { await self.show(candidate) }
                return .ran(outcome, final: !dry && Self.final(candidate, on: seen))
            },
            arrived: { await self.arrived(mine, mark) },
            answer: notice, stage: stage, timed: { timeline?.planStep(id: $0, tier: "live", attempt: $1, result: $2, ms: $3) })
        timeline?.decided(tier: "live")
        let end = await withTaskCancellationHandler { await BrainRun(brain: brain, body: body).run() } onCancel: { Task { await brain.cancel() } }
        guard await isCurrent(mine, mark) else { return .cancelled }
        switch end {
        case .done(let say):
            miss = nil
            if dry, !shown.isEmpty { return .shown(shown.map(\.words)) }
            if let say { notice(say) }
            return .done
        case .notChecked:
            miss = nil
            if dry, !shown.isEmpty { return .shown(shown.map(\.words)) }
            timeline?.renote(why: "live_not_checked")
            return .notChecked
        case .skipped(let next):
            miss = nil
            timeline?.renote(why: "destination_unchecked")
            return .skipped(next)
        case .failed(let sentence):
            timeline?.renote(why: "live_failed")
            notice("Failed: " + sentence)
            return .failed(sentence)
        case .privateScreen:
            if dispatched.isEmpty { return nil }
            let sentence = "SpaceWalk can’t share this screen."
            timeline?.renote(why: "live_private")
            notice("Failed: " + sentence)
            return .failed(sentence)
        case .tooManySteps: return .tooManySteps
        case .cancelled: return .cancelled
        case .handOver(let why):
            timeline?.planStep(id: "live", tier: "live", attempt: 1, result: "handed_over:" + why, ms: 0)
            let message = why == "budget" ? "The daily model limit was reached." : "The live model couldn’t finish. Check your connection and model key."
            if dispatched.isEmpty { liveProblem = message; return nil }
            notice("Failed: " + message)
            return .failed(message)
        }
    }

    /// Nothing that ran before the live brain took over runs again, nor does a step that cannot be taken back and already
    /// ran in this request. After a hand-over or a dropped connection, nothing is sent a second time in any other way.
    private func ranAlready(_ c: Candidate, on seen: Observation, before: Set<String>, again: Bool) -> Bool {
        let key = Self.liveKey(c, on: seen), sends = Self.sends(c, on: seen)
        // BrainRun checks point distance and screen changes together.
        if case .gesture(.point) = c.brainInput { return false }
        if c.repeatableKey { return false }
        if before.contains(key), !c.action.repeatable { return true }
        if dispatched.contains(key), sends || Self.final(c, on: seen) { return true }
        return sends && (before.contains("sent") || (again && dispatched.contains("sent")))
    }

    /// Whether the app or tab that the last step opened is there. Nil when it opened none, or that was seen to work.
    private func arrived(_ mine: Int, _ mark: Int) async -> Bool? {
        guard destination != nil else { return nil }
        return await waitForDestination(nil, mine, mark) == nil
    }

    /// Cannot be taken back, so only a check that saw it work counts. Enter in a search box is not one of these.
    private static func final(_ c: Candidate, on seen: Observation) -> Bool { irreversible(c, on: seen) && !searches(c, on: seen) }

    private static func searches(_ c: Candidate, on seen: Observation) -> Bool {
        guard case .pressEnter = c.action, let field = seen.focusedField, !field.secure else { return false }
        if field.role == "AXSearchField" { return true }
        // Not "address": that is also a shipping or email address, and Enter there submits a form.
        let names = Set([field.role, field.label ?? "", field.placeholder ?? ""].flatMap(StepCandidates.tokens))
        return !names.isDisjoint(with: ["search", "find", "filter", "url"])
    }

    /// Enter in a search box and Enter in a message are not the same step.
    private static func liveKey(_ c: Candidate, on seen: Observation) -> String {
        switch c.action {
        case .pressEnter: break
        // Its id says what kind of command it is, and its words which one: "volume up", "set volume to 40".
        case .workflow, .pim, .systemWorkflow: return "live|" + c.action.kind + "|" + c.plainWords
        default: return "live|" + replayKey(c, on: seen)
        }
        return "live|enter|" + seen.app.bundleId + "|" + (seen.focusedField?.label ?? seen.focusedField?.placeholder ?? "")
    }

    /// Something another person may get.
    private static func sends(_ c: Candidate, on seen: Observation) -> Bool {
        func says(_ text: String) -> Bool { let t = text.lowercased(); return ["send", "reply", "post", "submit", "forward", "publish"].contains { t.contains($0) } }
        switch c.action {
        case .pressEnter: return !searches(c, on: seen)
        case .pim(.compose(let request)): return request.send || request.id == "gmail.send"
        case .clickElement(let id): return says(seen.element(id: id)?.text ?? "")
        case .menuItem(_, let path): return says(path)
        default: return says(c.action.kind)
        }
    }

    private func show(_ candidate: Candidate) { shown.append((candidate.action, candidate.plainWords)) }

    /// One deadline (start's timer), attempt count and replay guard across local and hosted work.
    private func hard(_ goal: String, _ planner: HardPlanner, _ mine: Int, _ dry: Bool, _ mark: Int) async -> End {
        let timeline = RequestTimeline.current
        let store = timeline?.context ?? planner.context
        var second = false
        // Only the try right after an unusable reply is short. Later steps get the full time.
        var quick = false
        let cap = min(12, limits.steps)
        // Only fixed tokens and step rejection codes from hardStep. Never error descriptions or slots.
        var reasonCode = "hard_private"
        func record(_ code: String) {
            log?.log("hard_failure", ["reason": .string(code), "attempt": .number(second ? 2 : 1)])
        }
        func limited() -> End {
            record("hard_step_limit")
            timeline?.renote(why: "hard_step_limit")
            return .tooManySteps
        }
        func failure(_ reason: String, _ sentence: String, always: Bool = false) -> End {
            record(reason)
            timeline?.renote(why: reason)
            if acted, !always { return .notChecked }
            notice("Failed: " + sentence)
            return .failed(sentence)
        }
        if !history.isEmpty { stage("Checking the screen…") }
        else if timeline?.source == .handsFree { stage("Thinking…") }
        timeline?.decided(tier: "hard")
        timeline?.mark(.decisionEnd)
        if miss?.result == "hard" || miss?.result == "picker_unsure" { miss = nil }
        do {
            guard RequestTimeline.current?.source != .early else { return .cancelled }
            guard !protected else { throw HardFailure.privateScreen }
            let provider = try await planner.provider()
            while await isCurrent(mine, mark) {
                let canFinish = pendingReadback != nil || (history.last?.canFinish == true && miss == nil)
                guard history.count < cap || (history.count == cap && canFinish) else { return limited() }
                let before = history.count
                do {
                    reasonCode = "hard_front_unavailable"
                    guard let front = await planner.front(), ContextStore.withheld(front) == nil else { throw HardFailure.privateScreen }
                    store.write(front: front)
                    await perception.invalidate()
                    let seen = await perception.observe(app: await app())
                    reasonCode = "hard_observation_withheld"
                    guard !seen.localOnly, ContextStore.withheld(seen) == nil, !seen.unavailable, front.app.isSame(as: seen.app) else { throw HardFailure.privateScreen }
                    guard await isCurrent(mine, mark) else { return .cancelled }
                    if let previous = pendingReadback, let last = history.last, last.result == "unknown",
                       miss == nil || miss?.result == "unchanged", !previous.sameScreen(as: seen) {
                        history[history.count - 1] = .init(id: last.id, target: last.target, result: "changed")
                        pendingReadback = nil
                        miss = nil
                    }
                    if pendingReadback != nil, history.last?.result == "unknown" { return .notChecked }
                    store.write(tree: seen)
                    let snapshot = store.snapshot()
                    reasonCode = "hard_snapshot_changed"
                    guard snapshot.tree?.snapshotId == seen.snapshotId, let latest = snapshot.front, latest.sameWindow(as: front),
                          latest.focusedRole == front.focusedRole else { throw HardFailure.invalid }
                    reasonCode = "hard_context_withheld"
                    let context = try HardContext(goal: goal, history: history, failed: miss, snapshot: snapshot)
                    let image = UserDefaults.standard.bool(forKey: HardModels.vision) && !seen.truncated && !seen.withheld.contains(where: \.secure)
                        ? await planner.capture(front) : nil
                    reasonCode = "hard_front_changed"
                    guard let current = await planner.front(), current.sameWindow(as: front),
                          current.focusedRole == front.focusedRole, await isCurrent(mine, mark) else { throw HardFailure.privateScreen }
                    reasonCode = "hard_request_setup"
                    let reply = try await planner.next(context, image: image, provider: provider, escalation: second, quick: quick)
                    quick = false
                    guard await isCurrent(mine, mark) else { return .cancelled }
                    if reply.done {
                        guard history.last?.canFinish == true, miss == nil else {
                            reasonCode = "hard_done_without_evidence"
                            throw HardFailure.invalid
                        }
                        return .done
                    }
                    if reply.actions.isEmpty {
                        record("hard_blocked")
                        timeline?.renote(why: "hard_blocked")
                        return acted ? .notChecked : .stuck
                    }
                    guard history.count < cap else { return limited() }
                    let steps = reply.actions.map { PlanStep(id: $0.action.rawValue, slots: ["value": $0.value]) }
                    let stream = AsyncThrowingStream<PlanStep, Error> { c in steps.forEach { c.yield($0) }; c.finish() }
                    var runner = StepRunner(maxSteps: cap - before, label: { $0.id.replacingOccurrences(of: "_", with: " ").capitalized })
                    runner.failFast = true
                    let checklist = checklist, tier = second ? "hard_2" : "hard"
                    let end = await runner.run(stream, accept: { _ in true }, execute: { step, refs, _ in
                        await self.hardStep(step, goal, seen, front, planner, mine, dry, mark, first: refs.verified.isEmpty)
                    }, replan: { _, _ in nil }, checklist: { list in checklist(list); store.write(plan: list) },
                    timed: { step, attempt, result, ms in
                        timeline?.planStep(id: step.id, tier: tier, attempt: attempt, result: result, ms: ms)
                    })
                    guard await isCurrent(mine, mark) else { return .cancelled }
                    switch end {
                    case .done:
                        if dry { return .shown(shown.map(\.words)) }
                        miss = nil
                    case .tooManySteps: return limited()
                    case .stopped: return .cancelled
                    case .failed(let why, let step):
                        if why.hasSuffix(":not_checked") { return .notChecked }
                        // A repeated proposal says nothing about whether the whole goal is complete.
                        // Preserve the evidence for the step and stop without retrying or claiming failure.
                        if why.hasSuffix(":already_ran"), history.last?.canFinish == true {
                            record("hard_already_ran")
                            timeline?.renote(why: "hard_already_ran")
                            return .notChecked
                        }
                        if why.hasSuffix(":unchanged"), pendingReadback != nil {
                            // Let the next fresh look resolve delayed feedback, without dispatching again.
                            miss = nil
                            continue
                        }
                        reasonCode = "hard_" + String(why.split(separator: ":").last ?? "step_failed")
                        miss = .init(id: step?.id ?? "plan", target: step?.id == "click" ? step?.slots["value"] : nil, result: why)
                        throw HardFailure.invalid
                    }
                } catch HardFailure.privateScreen {
                    // The window can disappear during a tab change. Never retry a click
                    // or claim it failed just because its readback is unavailable.
                    if let last = history.last, last.id == "click_element", pendingReadback != nil || last.result == "changed",
                       reasonCode == "hard_front_unavailable" || reasonCode == "hard_observation_withheld" {
                        guard await isCurrent(mine, mark) else { return .cancelled }
                        timeline?.renote(why: reasonCode)
                        return .notChecked
                    }
                    throw HardFailure.privateScreen
                }
                catch HardFailure.missingKey { throw HardFailure.missingKey }
                catch HardFailure.budget { throw HardFailure.budget }
                catch {
                    guard await isCurrent(mine, mark) else { return .cancelled }
                    let issue = error as? HardIssue
                    if let issue { reasonCode = "hard_" + issue.rawValue }
                    if second || issue?.retryable == false || reasonCode == "hard_request_setup" {
                        return failure(reasonCode, "SpaceWalk couldn’t finish that request.")
                    }
                    record(reasonCode)
                    // A reply error does not invalidate evidence from a completed step.
                    second = true
                    quick = issue != nil
                    stage("Checking the screen…")
                }
            }
            return .cancelled
        } catch {
            guard await isCurrent(mine, mark) else { return .cancelled }
            switch error {
            case HardFailure.missingKey: return failure("hard_no_key", "Save an OpenAI or Gemini key in Settings for this request.", always: true)
            case HardFailure.budget: return failure("hard_budget", "This request would exceed the daily limit.", always: true)
            default: return failure(reasonCode, "SpaceWalk can’t share this screen.")
            }
        }
    }

    private func hardStep(_ step: PlanStep, _ goal: String, _ original: Observation, _ front: LiveFront,
                          _ planner: HardPlanner, _ mine: Int, _ dry: Bool, _ mark: Int, first: Bool) async -> StepOutcome {
        guard await isCurrent(mine, mark), let value = step.slots["value"] else { return .stop }
        await perception.invalidate()
        let seen = await perception.observe(app: await app())
        guard !seen.localOnly, !seen.unavailable, let current = await planner.front(),
              current.sameWindow(as: front), seen.app.isSame(as: original.app), seen.pageHost == original.pageHost,
              !first || seen.focusedField == original.focusedField else { return .missed(why: "screen_changed") }
        var span: Range<Int>?
        let action: Action
        var target: String?
        switch step.id {
        case "click":
            guard let e = original.elements.first(where: { $0.id == value }), !e.secure,
                  let now = seen.elements.first(where: { $0.id == value }), e == now else { return .missed(why: "target_changed") }
            target = value
            action = .clickElement(elementId: value)
        case "type":
            let words = Transcript.tokens(goal), text = Transcript.tokens(value)
            guard !text.isEmpty, text.count <= words.count, !value.contains(where: \.isNewline),
                  let i = (0...(words.count - text.count)).first(where: { words[$0...].starts(with: text) }),
                  goal.contains(value), seen.focusedField != nil else { return .missed(why: "invalid_text") }
            span = i..<(i + text.count)
            action = .typeText(text: value)
        case "key":
            switch value.lowercased() {
            case "enter", "return": action = .pressEnter
            case "escape", "esc": action = .pressEscape
            default: return .missed(why: "invalid_key")
            }
        case "open_app":
            let matches = StepCandidates.namedApps(StepCandidates.tokens(value), in: Config.apps + apps)
            guard let app = matches.first, matches.allSatisfy({ $0.bundleId == app.bundleId }),
                  !ContextStore.blocked(app.bundleId) else { return .missed(why: "invalid_app") }
            action = .openApp(bundleId: app.bundleId, name: app.name)
        case "open_url":
            guard let url = URL(string: value), url.scheme == "https", let host = url.host,
                  url.user == nil, url.password == nil, url.port == nil,
                  Spans.extract(from: goal).urls.contains(where: { Spans.toHttpURL($0.text) == value }) ||
                  Config.sites.contains(where: { $0.home == value && StepCandidates.tokens(goal).contains($0.option) })
            else { return .missed(why: "invalid_url") }
            action = .openSite(url: value, label: host)
        case "compose":
            guard let plan = ComposeRequest.match(goal, hint: value), plan.id == value else { return .missed(why: "invalid_compose") }
            action = .pim(.compose(plan))
        default: return .missed(why: "invalid_step")
        }
        let candidate = Candidate(id: "hard", snapshotId: seen.snapshotId, action: action, targetElementId: target,
                                  payload: span == nil ? nil : value, expectedPostcondition: "verified screen change",
                                  label: target.flatMap { seen.element(id: $0)?.text })
        if Self.irreversible(candidate, on: seen), current.windowTitle != front.windowTitle {
            return .missed(why: "title_changed")
        }
        guard !replays(candidate, on: seen) else { return .missed(why: "already_ran") }
        if let speech = SpeechTiming.current, !(await speech.waitIfNeeded(for: candidate)) { return .stop }
        guard await isCurrent(mine, mark) else { return .stop }
        let outcome = await run(Pick(candidate: candidate, span: span, riskHigh: false, unsure: false,
                                     observation: seen, mark: mark, hard: true))
        RequestTimeline.current?.stepRan()
        guard await isCurrent(mine, mark) else { return .stop }
        guard outcome.result.status == .acknowledged else { return .missed(why: "step_failed") }
        if dry {
            shown.append((action, candidate.plainWords))
            return .verified(app: nil, host: nil)
        }
        if outcome.verification.outcome == .failed { return .missed(why: "verification_failed:" + outcome.verification.evidence.rawValue) }
        if outcome.verification.outcome == .unknown {
            if destination != nil {
                if let stop = await waitForDestination(nil, mine, mark) {
                    return stop == .cancelled ? .stop : .missed(why: "not_checked")
                }
                return .verified(app: nil, host: nil)
            }
            // A generic screen change cannot confirm a send or delete.
            if pendingReadback == nil { return .missed(why: "not_checked") }
            _ = await settle(from: nil, mine)
            await perception.invalidate()
            let after = await perception.observe(app: await app())
            guard await isCurrent(mine, mark), !after.unavailable, !after.localOnly, !seen.sameScreen(as: after) else {
                return .missed(why: "unchanged")
            }
            if case .typeText(let text, _) = action, let preview = after.focusedField?.valuePreview,
               !preview.contains(text) { return .missed(why: "not_checked") }
            pendingReadback = nil
            history[history.count - 1] = .init(id: action.kind, target: target, result: "changed")
        }
        return .verified(app: seen.app, host: seen.pageHost)
    }

    private func replays(_ candidate: Candidate, on seen: Observation) -> Bool {
        return dispatched.contains(Self.replayKey(candidate, on: seen))
            || (dispatched.contains("irreversible") && Self.irreversible(candidate, on: seen))
    }

    private static func replayKey(_ c: Candidate, on seen: Observation) -> String {
        switch c.action {
        case .typeText(let text, _), .workflow(.type(let text)), .workflow(.dictate(let text)):
            return "type|" + text
        case .workflow(.visit(let url)): return "url|" + url.absoluteString
        case .openSite(let url, _): return "url|" + url
        default: break
        }
        return key(c, on: seen) ?? c.action.kind
    }

    private static func irreversible(_ c: Candidate, on seen: Observation) -> Bool {
        switch c.action {
        case .pressEnter: return true
        case .pim(.compose(let request)): return request.send || request.id == "gmail.send"
        case .clickElement(let id):
            guard let text = seen.element(id: id)?.text, !text.isEmpty else { return true }
            return !StepRunner.repeatable(text.lowercased()) || Config.isDenied(text: text)
        default: return !StepRunner.repeatable(c.action.kind)
        }
    }

    /// The trained picker on the whole request, before the rules. Nil: today's path decides, as it does without the model.
    private func pickFirst(_ goal: String, _ picker: any CommandPicker, _ result: PickerResult, _ mine: Int, _ dry: Bool, _ input: Double, _ mark: Int) async -> End? {
        let timeline = RequestTimeline.current
        // The decision starts here: the timeline samples how fresh the live context is.
        timeline?.mark(.decisionStart)
        timeline?.model("picker", ms: result.ms)
        let resolver = SlotResolver(apps: apps)
        let said = PickerPolicy.withoutFillers(goal)
        var decision = PickerPolicy.decide(result, schema: picker.schema, catalog: router.catalog, resolver: resolver, text: said)
        func note(_ d: PickerDecision) {
            // Ids, probabilities and tokens of ours; the slots are the user's words and stay out.
            log?.log("picker", ["ms": .number((result.ms * 10).rounded() / 10), "id": .string(result.bestId),
                                "p": .number((result.confidence * 1000).rounded() / 1000), "none": .number((result.noneProbability * 1000).rounded() / 1000),
                                "multi": .number((result.multi * 1000).rounded() / 1000), "decision": .string(d.token)])
        }
        switch decision {
        case .none:
            note(decision)
            timeline?.mark(.decisionEnd)
            timeline?.decided(tier: "picker")
            return noMatch()
        case .multi(let ids):
            note(decision)
            guard let localPlanner else { return hardPlanner == nil ? nil : escalate("planner_missing") }
            if let end = await planPicked(goal, ids: ids, planner: localPlanner, mine, dry, mark) { return end }
            return hardPlanner == nil ? nil : escalate("plan_empty")
        case .unsure(let why) where !why.hasPrefix("slot:"):
            note(decision)
            return unsure(goal, result)
        default: break
        }
        // One workflow: look once, so the step is one this screen can run.
        let front = await app()
        await perception.prepareFirstLook(app: front)
        let seen = await perception.observe(app: front)
        guard await isCurrent(mine, mark) else { return .cancelled }
        guard !seen.unavailable, macOnly || !seen.localOnly else { note(.unsure("screen")); return nil }
        if case .unsure = decision {
            // A slot the tags missed: the router's own slot parser for the same words.
            let route = router.route(goal, screen: ScreenContext(seen), apps: apps)
            decision = PickerPolicy.decide(result, schema: picker.schema, catalog: router.catalog, resolver: resolver, route: route, text: said)
        }
        guard case .workflow(let step) = decision else { note(decision); return unsure(goal, result) }
        timeline?.mark(.decisionEnd)
        if step.id == "yt.first", ["youtube.com", "www.youtube.com", "m.youtube.com"].contains(seen.pageHost) {
            note(decision)
            return await video(SiteShortcuts.video(goal) ?? .video(sorted: false), seen, mine, dry, mark)
        }
        if step.id == "mail.check" || step.id == "gmail.inbox" {
            note(decision)
            return await mail(.inbox, step.id == "gmail.inbox" ? "gmail" : goal, mine, dry, mark)
        }
        if WritingCatalog.targets[step.id] != nil, let request = ComposeRequest.match(goal, hint: step.id) {
            note(decision)
            return await compose(request, mine, dry, mark)
        }
        var progress = Progress()
        if WorkflowRegistries.localRoutes.contains(step.id) {
            note(decision)
            // Apps, Finder places, the site shortcuts and music: the route that already runs them takes the words.
            // Words its rules can't read ("chrome kholo") go as the picked step's own words ("open Google Chrome").
            let ruled = router.route(goal, screen: ScreenContext(seen), apps: apps).rule?.id == step.id
            let words = ruled ? goal : RouterRule.say(id: step.id, slots: step.slots) ?? goal
            RequestTimeline.current?.decided(tier: "picker")
            return await go(words, mine, dry, input, mark, &progress, mode: .words(tier: "picker"))
        }
        guard workflows.candidate(id: step.id, slots: step.slots, on: seen) != nil else {
            note(.unsure("workflow_unavailable"))
            return unsure(goal, result)
        }
        note(decision)
        lastSeen = seen
        RequestTimeline.current?.decided(tier: "picker")
        return await go(goal, mine, dry, input, mark, &progress, mode: .picked(step))
    }

    /// A request of several clauses, planned by the on-device planner over each clause's pick and the whole
    /// request's shortlist. Nil when there is nothing to plan over or no plan: the clauses run one by one.
    private func planClauses(_ goal: String, _ clauses: [String], _ picker: any CommandPicker, _ planner: any Planner,
                             _ mine: Int, _ dry: Bool, _ mark: Int) async -> End? {
        var ids: [String] = [], ms = 0.0
        func add(_ id: String) { if router.catalog[id] != nil, !ids.contains(id) { ids.append(id) } }
        for text in clauses {
            guard let r = try? picker.pick(PickerPolicy.withoutFillers(text)) else { return nil }
            ms += r.ms
            if r.confidence >= r.noneProbability { add(r.bestId) }
        }
        if let whole = try? picker.pick(PickerPolicy.withoutFillers(goal)) { ms += whole.ms; whole.shortlist.forEach(add) }
        RequestTimeline.current?.model("picker", ms: ms)
        log?.log("picker", ["ms": .number((ms * 10).rounded() / 10), "decision": .string("clauses"), "clauses": .number(Double(clauses.count))])
        guard !ids.isEmpty else { return nil }
        return await planPicked(goal, ids: Array(ids.prefix(picker.schema.shortlistSize)), planner: planner, mine, dry, mark)
    }

    /// A request the picker flagged as several steps, planned by the on-device planner over the picker's shortlist.
    /// Nil when it has no plan: today's path (the hosted model) decides.
    private func planPicked(_ goal: String, ids: [String], planner: any Planner, _ mine: Int, _ dry: Bool, _ mark: Int) async -> End? {
        let front = await app()
        let catalog = router.catalog, start = Mono.now()
        func plan(_ context: ScreenContext) -> (Route, PlanFeed) {
            let route = PickerPolicy.route(ids, from: router.route(goal, screen: context, apps: apps), ms: 0)
            return (route, PlanFeed(planner.stream(goal, shortlist: route, screen: ScreenSummary(context)),
                                    accept: { route.accepts($0, catalog: catalog, request: goal) }, changed: {}))
        }
        // Live mode: the planner starts from the store's fresh context while the look runs, instead of after it.
        let live = front == nil ? RequestTimeline.current?.context?.snapshot().screenContext() : nil
        // Pass 3 can plan from the shortlist alone while the executor gets its mandatory fresh look.
        let early = live.map(plan) ?? (picker?.schema.takesScreen == true
            ? plan(ScreenContext(bundleId: front?.bundleId ?? "", appName: front?.name ?? "")) : nil)
        await perception.prepareFirstLook(app: front)
        let seen = await perception.observe(app: front)
        guard await isCurrent(mine, mark), !seen.unavailable, !seen.localOnly else {
            await early?.1.finish(invalid: false)
            return await isCurrent(mine, mark) ? nil : .cancelled
        }
        lastSeen = seen
        // The look found another app in front than the store had: plan again from the look.
        let (route, feed): (Route, PlanFeed)
        if let early, live == nil || live?.bundleId == seen.app.bundleId { (route, feed) = early }
        else {
            await early?.1.finish(invalid: false)
            (route, feed) = plan(ScreenContext(seen))
        }
        // Do not leave a stalled local planner holding the request until the overall deadline.
        let timeout = hardPlanner == nil ? nil : Task {
            try await Task.sleep(for: .seconds(max(0, 1 - (Mono.now() - start))))
            await feed.finish(invalid: true)
        }
        let next = await withTaskCancellationHandler { await feed.next(0) } onCancel: {
            Task { await feed.finish(invalid: true) }
        }
        timeout?.cancel()
        let first: PlanStep? = if case .step(let step) = next { step } else { nil }
        RequestTimeline.current?.mark(.decisionEnd)
        let ms = (Mono.now() - start) * 1000
        RequestTimeline.current?.model("local_planner", ms: ms)
        log?.log("local_planner", ["ms": .number(ms.rounded()), "shortlist": .number(Double(ids.count)), "first": .string(first?.id ?? "")])
        guard first != nil else { await feed.finish(invalid: false); return nil }
        guard await isCurrent(mine, mark) else { await feed.finish(invalid: false); return .cancelled }
        RequestTimeline.current?.decided(tier: "local_planner")
        return await runPlan(goal, route: route, feed: feed, mine, dry, mark, already: 0)
    }

    /// The whole request planned at once, when it has more than one clause. Nil when the planner has no plan for it.
    private func planWhole(_ goal: String, _ mine: Int, _ dry: Bool, _ mark: Int) async -> End? {
        let front = await app()
        await perception.prepareFirstLook(app: front)
        let seen = await perception.observe(app: front)
        guard await isCurrent(mine, mark) else { return .cancelled }
        guard !seen.unavailable, !seen.localOnly else { return nil }
        lastSeen = seen
        guard case .plan(let route, let feed) = await routeFirst(goal, on: seen, opening: nil) else { return nil }
        guard await isCurrent(mine, mark) else { return .cancelled }
        return await runPlan(goal, route: route, feed: feed, mine, dry, mark, already: 0)
    }

    /// Hosted recovery takes the first missed check. Without it, StepRunner retains its local retry and replan.
    private func runPlan(_ goal: String, route: Route, feed: PlanFeed, _ mine: Int, _ dry: Bool, _ mark: Int, already: Int) async -> End {
        planStepEnd = nil
        let timeline = RequestTimeline.current
        var runner = StepRunner(maxSteps: max(1, min(12, limits.steps) - already), label: { Self.planLabel($0) })
        runner.failFast = hardPlanner != nil
        let checklist = checklist, store = timeline?.context
        let end = await runner.run(feed: feed,
            execute: { step, refs, attempt in await self.runPlanStep(goal, step, refs, attempt, mine, dry, mark) },
            replan: { refs, missed in await self.freshPlan(goal, refs, missed, mine, mark) },
            // Each step started, verified or failed wakes the live loop too.
            checklist: { list in checklist(list); store?.write(plan: list) },
            timed: { step, attempt, result, ms in
                timeline?.planStep(id: step.id, tier: Self.planTier(step, ran: result), attempt: attempt, result: result, ms: ms)
            })
        switch end {
        case .done: return dry && !shown.isEmpty ? .shown(shown.map(\.words)) : .done
        case .stopped: return planStepEnd ?? .cancelled
        case .tooManySteps: return because("step_limit:\(min(12, limits.steps))", .tooManySteps)
        case .failed(let why, let step):
            guard await isCurrent(mine, mark) else { return .cancelled }
            if hardPlanner != nil {
                if miss == nil { miss = .init(id: step?.id ?? "plan", target: nil, result: why) }
                return .unchanged
            }
            timeline?.renote(why: "plan:" + why)
            let sentence = step.map { "SpaceWalk couldn’t \(Self.planLabel($0).lowercased()), so it stopped." } ?? "SpaceWalk couldn’t plan the rest of that, so it stopped."
            notice("Failed: " + sentence)
            return .failed(sentence)
        }
    }

    /// Who runs a plan's step, for the timeline: a registry, a route that takes words, or the decider.
    private nonisolated static func planTier(_ step: PlanStep, ran: String) -> String {
        if step.id == PlanStep.freeId { return "free" }
        return WorkflowRegistries.localRoutes.contains(step.id) ? "local_route" : "workflow"
    }

    /// The step's words for the checklist: the rule's words with its slots, the free text, or the catalog's example.
    nonisolated static func planLabel(_ step: PlanStep) -> String {
        let words = step.id == PlanStep.freeId ? step.slots["text"] : RouterRule.say(id: step.id, slots: step.slots)
            ?? (step.slots.isEmpty ? WorkflowCatalog.shared[step.id]?.say.first : nil)
        guard let words, let first = words.first else { return step.id }
        return first.uppercased() + words.dropFirst()
    }

    /// One attempt at one step of a plan: a registry runs a catalog workflow; the step's words go to the route that
    /// takes them (an app, a site shortcut) or, for a step no route runs, to the decider.
    private func runPlanStep(_ goal: String, _ step: PlanStep, _ refs: PlanReferences, _ attempt: Int, _ mine: Int, _ dry: Bool, _ mark: Int) async -> StepOutcome {
        guard await isCurrent(mine, mark) else { planStepEnd = .cancelled; return .stop }
        if let stop = await waitForDestination(Self.planLabel(step), mine, mark) {
            planStepEnd = stop
            return .stop
        }
        var progress = Progress()
        let timeline = RequestTimeline.current
        let end: End
        if WritingCatalog.targets[step.id] != nil {
            let instruction = step.slots["instruction"] ?? goal
            guard attempt == 1, goal.contains(instruction),
                  let request = ComposeRequest.match(instruction, hint: step.id), request.id == step.id else { return .stop }
            end = await compose(request, mine, dry, mark)
        } else if let seen = lastSeen, step.id != PlanStep.freeId, workflows.candidate(id: step.id, slots: step.slots, refs: refs, on: seen) != nil {
            end = await go(goal, mine, dry, Mono.now(), mark, &progress, mode: .workflow(step, refs))
        } else {
            let local = WorkflowRegistries.localRoutes.contains(step.id)
            let words = step.id == PlanStep.freeId ? step.slots["text"] : RouterRule.say(id: step.id, slots: step.slots)
                ?? (step.slots.isEmpty ? router.catalog[step.id]?.say.first : nil)
            guard let words else { return .missed(why: "no_words") }
            end = await go(words, mine, dry, Mono.now(), mark, &progress, mode: .words(tier: local ? "plan_local_route" : nil))
        }
        let why = timeline?.takeWhy()
        switch end {
        case .done, .alreadyOpen:
            let after = await perception.observeApp(await app())
            return .verified(app: after.unavailable ? nil : after.app, host: after.pageHost)
        case .shown where dry:
            // A dry run shows each step in turn: nothing ran, so the next step has nothing to wait on.
            return .verified(app: nil, host: nil)
        case .unchanged, .stuck, .repeated, .undecided, .needsVision, .missingTarget, .notForMe:
            return .missed(why: why ?? String("\(end)".prefix { $0 != "(" }))
        default:
            // The step's own guard stands for the request.
            if let why { timeline?.note(why: why) }
            planStepEnd = end
            return .stop
        }
    }

    /// A new plan for what is left, from a fresh look. Nil when there is none, or the look is protected.
    private func freshPlan(_ goal: String, _ refs: PlanReferences, _ missed: PlanStep, _ mine: Int, _ mark: Int) async -> [PlanStep]? {
        guard await isCurrent(mine, mark) else { return nil }
        await perception.invalidate()
        let seen = await perception.observe(app: await app())
        guard await isCurrent(mine, mark), !seen.unavailable, !seen.localOnly else { return nil }
        lastSeen = seen
        let context = ScreenContext(seen)
        let route = router.route(goal, screen: context, apps: apps)
        let steps = (try? await planner.replan(goal, verified: refs.verified, missed: missed, shortlist: route, screen: ScreenSummary(context))) ?? []
        let taken = route.accepts(steps, catalog: router.catalog, request: goal)
        log?.log("replan", ["planner": .string(planner.name), "missed": .string(missed.id), "verified": .number(Double(refs.verified.count)),
                            "plan": .string(taken ? steps.map(\.id).joined(separator: ",") : "")])
        return taken ? steps : nil
    }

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
            guard let target = screen.elements.first(where: { $0.id == id }) else { return false }
            let name = StepCandidates.tokens(target.text)
            if name.first == "new", ["make", "create"].contains(verb),
               rest == name || rest == ["a"] + name { return true }
            guard ["click", "tap", "press"].contains(verb), !name.isEmpty else { return false }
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
        if case .shortcut(let combo) = c.brainInput { return "shortcut|" + combo.label }
        if case .gesture(.point(let p, _)) = c.brainInput { return "point|\(Int(p.x))|\(Int(p.y))" }
        guard !c.action.repeatable, !c.action.types else { return nil }
        let what: String = switch c.action {
        case .clickElement(let id): seen.element(id: id).map { $0.role + "|" + label($0.text) } ?? id
        case .openApp(let bundleId, _): bundleId.lowercased()
        case .menuItem(_, let path): path
        case .openSite(let url, _), .webSearch(let url, _, _): url
        default: ""
        }
        let prefix: String
        switch c.brainInput {
        case .gesture(.doubleClick): prefix = "double|"
        case .gesture(.rightClick): prefix = "right|"
        case .gesture(.drag(let end)): prefix = "drag|" + end.text + "|"
        default: prefix = ""
        }
        return prefix + c.action.kind + "|" + what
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
