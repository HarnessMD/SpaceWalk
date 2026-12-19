import Foundation

/// What the run needs of the typed loop: its eyes, its guarded hands and its stop.
struct BrainBody: Sendable {
    var goal: String
    var dry: Bool
    var limit: Int
    var apps: [Config.AppEntry]
    /// Steps of this request that ran before the brain got it.
    var ran: [JSONValue]
    var isCurrent: @Sendable () async -> Bool
    var front: @Sendable () async -> LiveFront?
    /// A new look, past the cache.
    var look: @Sendable () async -> Observation
    var fingerprint: @Sendable () async -> Int?
    /// Nil with the Vision switch off.
    var picture: @Sendable (LiveFront) async -> HardPicture?
    var voice: @Sendable () -> Data?
    /// Through the same runner, gate and checks as every other step. `again`: the connection dropped after a step ran.
    var act: @Sendable (_ step: Candidate, _ span: Range<Int>?, _ on: Observation, _ again: Bool) async -> BrainStep
    /// Waits for the app or tab that the last step opened. Nil: it opened none.
    var arrived: @Sendable () async -> Bool?
    var answer: @Sendable (String) -> Void
    var stage: @Sendable (String) -> Void
    /// Ids and tokens of ours, never a name or a word.
    var timed: @Sendable (_ tool: String, _ attempt: Int, _ result: String, _ ms: Double) -> Void
}

enum BrainStep: Sendable {
    /// `final`: it cannot be taken back (a send, a delete).
    case ran(ExecutionOutcome, final: Bool)
    /// It ran before in this request, and was not run again.
    case already
    /// A stop, or the person is still talking.
    case stopped
}

enum BrainEnd: Sendable, Equatable {
    case done(say: String?)
    /// Steps ran, and whether they did all of it could not be seen. No failure.
    case notChecked
    /// An app or tab was not seen to open, so this next step did not run.
    case skipped(String)
    case failed(String)
    case privateScreen
    case tooManySteps
    case cancelled
    /// The brain could not be reached or had nothing. Today's path goes on from what was done.
    case handOver(String)
}

/// Carries one request through: the words and the screen out, steps in, each step's truth back, until it is over.
struct BrainRun: Sendable {
    let brain: any LiveBrain
    let body: BrainBody

    private struct State {
        var seen: Observation
        var front: LiveFront
        // Screen changes after a later step cannot confirm an earlier press.
        var unknownPresses: [(window: LiveFront, control: String, frame: Frame?)] = []
        var picture: HardPicture?
        var written: Set<String> = []
        var draftWritten = false
        var draftTargets: [Element] = []
        var lookedAfterMiss = false
        // An unknown result or possible send stays blocked for this request.
        var points: [(app: String, point: ScreenPoint, before: Observation, permanent: Bool, unknown: Bool)] = []
        /// What was typed and on which page: the same words go into one field only, unless the person asked for more.
        var typed: [(text: String, page: String)] = []
        /// A field that typing changed though it was not the one typed in. Done cannot be said any more.
        var stray = false
        var checklist: [String] = []
        var completed = 0
        var response = ""
        var steps = 0
        var calls = 0
        /// Misses since the last step that worked. Two: the model is told to change its way. Three: the request has failed.
        var misses = 0
        /// What the last miss was, until a step or a new look overtakes it.
        var missed: String?
        var checked = true
        var did: [JSONValue] = []
        /// The last step opened an app or a tab that was not seen to be there.
        var adrift = false
        /// The connection dropped after a step ran.
        var again = false
        /// The last step's name and the screen it ran on. The same step on the same screen never runs twice.
        var last: (key: String, on: Observation)?
    }

    func run() async -> BrainEnd {
        let first = await see()
        guard case .screen(let seen, let front) = first else { return await blind(first, ranSome: !body.ran.isEmpty) }
        var state = State(seen: seen, front: front), voice = body.voice(), tries = 0
        state.did = body.ran
        var front0 = front
        body.stage("Thinking…")
        while await body.isCurrent() {
            tries += 1
            var events: AsyncStream<BrainEvent>
            do {
                state.picture = wantsPicture(state.seen) || namesShared(state.seen) ? await body.picture(front0) : nil
                events = try await brain.begin(BrainTurn(text: opening(state, front0), voice: voice, picture: state.picture?.jpeg))
            } catch {
                guard await body.isCurrent(), !(error is CancellationError) else { return .cancelled }
                let failure = error as? BrainFailure ?? .network
                events = AsyncStream { $0.yield(.lost(failure)); $0.finish() }
            }
            var gone: Set<String> = []
            stream: for await event in events {
                guard await body.isCurrent() else { await brain.cancel(); return .cancelled }
                switch event {
                case .text(let delta):
                    state.response += String(delta.prefix(max(0, 12000 - state.response.count)))
                    BrainDisplay.update?(state.response, state.checklist, state.completed)
                case .cancelled(let ids): gone.formUnion(ids)
                case .calls(let calls):
                    switch await steps(calls.filter { !gone.contains($0.id) }, &state) {
                    case .answer(let results):
                        do { try await brain.answer(results) } catch {
                            // The stream says so too, with `.lost`, unless the limit ended it.
                            if error as? BrainFailure == .budget { return .handOver(BrainFailure.budget.rawValue) }
                        }
                    case .over(let end, let results):
                        if end == .cancelled { await brain.cancel() } else { await brain.finish(words: body.goal, outcome: Self.outcome(end), last: results) }
                        return end
                    }
                case .done:
                    if state.steps == 0, state.misses == 0, !state.response.isEmpty {
                        BrainDisplay.answered?.mark()
                        await brain.finish(words: body.goal, outcome: "answered", last: [])
                        return .done(say: BrainDisplay.update == nil ? state.response : nil)
                    }
                    if tries < 2, state.steps == 0, state.did.isEmpty {
                        await brain.cancel()
                        break stream
                    }
                    let end = settled(state)
                    await brain.finish(words: body.goal, outcome: Self.outcome(end), last: [])
                    return end
                case .lost(let why):
                    // Once more, told what was done. The voice is heard again only when nothing was.
                    guard tries < 2, ![.budget, .off, .missingKey].contains(why) else { return .handOver(why.rawValue) }
                    break stream
                }
            }
            guard await body.isCurrent() else { return .cancelled }
            guard tries < 2 else { return .handOver(BrainFailure.network.rawValue) }
            state.response = ""
            if state.steps > 0 { voice = nil; state.again = true }
            body.stage("Reconnecting…")
            try? await Task.sleep(for: .milliseconds(320))
            let look = await see()
            guard case .screen(let now, let at) = look else { return await blind(look, ranSome: !state.did.isEmpty) }
            state.seen = now; state.front = at; front0 = at
        }
        await brain.cancel()
        return .cancelled
    }

    /// It stopped without calling `finish`.
    private func settled(_ state: State) -> BrainEnd {
        // It never said that it was done. What it did say may be that it was not, or steps may be left.
        if state.steps == 0 { return .handOver("no_finish") }
        if let missed = state.missed { return .failed(missed) }
        return .notChecked
    }

    private static func outcome(_ end: BrainEnd) -> String {
        switch end {
        case .done: "done"
        case .notChecked, .skipped: "not checked"
        case .failed: "failed"
        default: "stopped"
        }
    }

    private func opening(_ state: State, _ front: LiveFront) -> String {
        var json: [String: JSONValue] = ["person_said": .string(body.goal), "screen": .object(BrainFacts.screen(state.seen, front: front))]
        if !state.did.isEmpty { json["already_done"] = .array(state.did) }
        if body.dry { json["rehearsal"] = "Steps are shown to the person and not carried out, so the screen stays as it is. Take each one as done." }
        return WireJSON.text(WireJSON.plain(json))
    }

    private enum Look { case screen(Observation, LiveFront), hidden, unread }

    /// A private screen is the end at once. An app that is still opening, a switch between the two looks or a busy app
    /// gets three seconds.
    private func see() async -> Look {
        let end = Mono.now() + 3
        while true {
            let raw = await body.look(), front = await body.front()
            if let front, let safe = BrainFacts.safe(raw, front: front) { return .screen(safe, front) }
            if raw.localOnly || ContextStore.withheld(raw) != nil || front.map({ ContextStore.withheld($0) != nil }) == true { return .hidden }
            guard Mono.now() < end, await body.isCurrent() else { return .unread }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// The end when there is no screen to go on from.
    private func blind(_ look: Look, ranSome: Bool) async -> BrainEnd {
        guard await body.isCurrent() else { return .cancelled }
        if case .hidden = look { return .privateScreen }
        return ranSome ? .notChecked : .handOver("unreadable")
    }

    // MARK: Steps

    private enum Turn { case answer([BrainResult]), over(BrainEnd, [BrainResult]) }

    /// One batch, in order. Once a step fails, the ones after it were planned for a screen that is not there.
    private func steps(_ calls: [BrainCall], _ state: inout State) async -> Turn {
        var results: [BrainResult] = [], broken = false, picture: Data?
        func show(_ state: inout State, _ front: LiveFront?) async {
            guard let front else { return }
            state.picture = await body.picture(front)
            picture = state.picture?.jpeg
        }
        for call in calls {
            guard await body.isCurrent() else { return .over(.cancelled, []) }
            guard !broken else { results.append(BrainResult(call: call, body: ["result": "Not done, because the step before it did not run."])); continue }
            state.calls += 1
            // Looks and unclear calls use no step, so they have an end of their own.
            guard state.calls <= body.limit * 3 else { return .over(.tooManySteps, results) }
            let start = Mono.now(), tool = BrainTools.all.contains { $0.name == call.name } ? call.name : "unknown"
            func note(_ result: String) { body.timed(tool, state.misses + 1, result, (Mono.now() - start) * 1000) }
            var missed: String?, stepped = false, said: [String: JSONValue] = [:]

            var hands = BrainHands(goal: body.goal, apps: body.apps, seen: state.seen, dry: body.dry)
            var move = hands.move(call, picture: state.picture)
            if case .unclear = move, state.picture == nil {
                await show(&state, await body.front())
                // No picture to be had: names and numbers are all there is.
                if state.picture == nil { hands.blind = true; move = hands.move(call) }
            }
            switch move {
            case .answer(let text):
                BrainDisplay.answered?.mark()
                BrainDisplay.update?(text, state.checklist, state.completed)
                results.append(BrainResult(call: call, body: ["result": "answered"]))
                note("answered")
                if !state.checked || state.missed != nil || state.adrift || state.stray {
                    if BrainDisplay.update == nil { body.answer(text) }
                    return .over(.notChecked, results)
                }
                return .over(.done(say: BrainDisplay.update == nil ? text : nil), results)
            case .plan(let lines):
                state.checklist = lines
                state.completed = 0
                BrainDisplay.update?("", lines, 0)
                said["result"] = "Plan shown."
                note("planned")
            case .finish(let done, let say):
                if done, let failure = state.missed {
                    note("unresolved")
                    results.append(BrainResult(call: call, body: ["result": "unresolved"]))
                    return .over(state.lookedAfterMiss ? .notChecked : .failed(failure), results)
                }
                if !done, state.missed != nil {
                    missed = state.missed ?? Self.line(say) ?? "SpaceWalk couldn’t finish that request."
                    said["result"] = "Try a different way first."
                    broken = true
                    break
                }
                results.append(BrainResult(call: call, body: ["result": "ok"]))
                let end: BrainEnd
                // The model says it is done; the results say whether it is.
                if !done { end = .failed(Self.line(say) ?? "The condition wasn’t met.") }
                else { end = state.checked && !state.adrift && !state.stray ? .done(say: Self.line(say)) : .notChecked }
                note(done ? "done" : "not_done")
                return .over(end, results)
            case .look(let wait, let withPicture):
                let before = state.seen
                if wait > 0 { await settle(quiet: 0.3, limit: wait, from: await body.fingerprint()) }
                let look = await see()
                guard case .screen(let now, let front) = look else { return .over(await blind(look, ranSome: !state.did.isEmpty), []) }
                state.seen = now; state.front = front
                // The screen may show that it is done after all, but no step showed it.
                if state.missed != nil { state.checked = false; state.lookedAfterMiss = true }
                if state.adrift, await body.arrived() != false { state.adrift = false }
                said = ["result": "ok", "screen": .object(BrainFacts.screen(now, front: front, before: before))]
                state.picture = nil; picture = nil
                if withPicture || wantsPicture(now) { await show(&state, front) }
                note("looked")
            case .unclear(let why):
                missed = "SpaceWalk couldn’t tell which one you meant."
                said["result"] = .string("Not done. " + why + " The picture shows the window now.")
                broken = true
                note("unclear")
            case .no(let why, let miss):
                missed = miss ?? "The live model returned an invalid action."
                said["result"] = .string("Not done. " + why)
                broken = true
                note(miss == nil ? "unclear" : "no_target")
            case .act(let candidate, let span):
                // Names can change as the caret moves. Only a distinct, explicitly requested
                // second field is safe after a connection drops.
                if state.again, let field = candidate.writingField(in: state.seen) {
                    let other = candidate.targetElementId.flatMap { state.seen.element(id: $0) }
                    let named = other.map { !$0.text.isEmpty && $0.hasTwin != true && BrainHands.fold(body.goal).contains(BrainHands.fold($0.text)) } ?? false
                    let multiple = body.goal.range(of: #"(?i)\b(and|both|each|fields|form)\b"#, options: .regularExpression) != nil
                    let distinct = other.map { target in
                        !state.draftTargets.isEmpty && state.draftTargets.allSatisfy {
                            $0.id != target.id && $0.frame != target.frame && $0.text != target.text
                        }
                    } ?? false
                    if state.written.contains(field) || (state.draftWritten && !(multiple && named && distinct)) {
                        said["result"] = "Already typed in that field. Continue without typing again."
                        broken = true
                        break
                    }
                }
                if case .gesture(.point(let p, _)) = candidate.brainInput {
                    guard let frame = state.picture, !state.points.contains(where: {
                        $0.app == state.seen.app.bundleId && hypot($0.point.x - p.x, $0.point.y - p.y) <= 20
                            && ($0.permanent || $0.before.sameScreen(as: state.seen))
                    }), !state.unknownPresses.contains(where: {
                        // The same control, pressed by name before.
                        $0.frame?.holds(p) == true && $0.window.sameWindow(as: state.front)
                    }) else {
                        missed = "SpaceWalk couldn’t safely repeat this click."
                        said["result"] = "Use another control."
                        broken = true
                        break
                    }
                    if Mono.now() - frame.capturedAt >= 1 {
                        guard let front = await body.front(), let current = await body.picture(front),
                              frame.matches(current, around: p) else {
                            missed = "The window changed before the click."
                            said["result"] = "Look again before clicking."
                            broken = true
                            break
                        }
                    }
                }
                let page = state.seen.app.bundleId + "|" + (state.seen.pageHost ?? ""), words = Self.words(candidate)
                if let words, !repeats(words), state.typed.contains(where: { $0.text == words && $0.page == page }) {
                    said["result"] = "Not done. Those words are already in a field, and the person said them once. Go on with what is left. If that was the wrong field, clear it first."
                    broken = true
                    note("typed_before")
                    break
                }
                state.picture = nil
                picture = nil
                guard !state.adrift else { return .over(.skipped(candidate.plainWords), results) }
                guard state.steps < body.limit else { return .over(.tooManySteps, results) }
                let control: String?
                var pressed: Frame?
                switch candidate.action {
                case .clickElement(let id):
                    let element = state.seen.element(id: id)
                    control = element.map { $0.role + "|" + BrainHands.fold($0.text) }
                    pressed = element?.frame
                // Tab and the arrows are pressed several times on purpose.
                case .menuItem(_, let path) where !candidate.repeatableKey: control = "menu|" + BrainHands.fold(path)
                default: control = nil
                }
                let window = state.front
                if let control, state.unknownPresses.contains(where: { $0.control == control && $0.window.sameWindow(as: window) })
                    || state.points.contains(where: { $0.unknown && $0.app == state.seen.app.bundleId && pressed?.holds($0.point) == true }) {
                    said["result"] = "This press was sent but not confirmed. Do not press it again. Look or report what could not be checked."
                    state.checked = false
                    broken = true
                    note("unconfirmed_repeat")
                    break
                }
                let key = candidate.action.kind + "|" + (TypedLoop.key(candidate, on: state.seen) ?? candidate.payload ?? candidate.action.kind)
                if let last = state.last, last.key == key, last.on.sameScreen(as: state.seen), !candidate.repeatableKey, !Self.mayRepeat(candidate.action) {
                    missed = "That step already ran on this screen."
                    said["result"] = "Not done. That step already ran on this very screen. Try another way."
                    broken = true
                    note("repeat")
                    break
                }
                if state.checklist.indices.contains(state.completed) { body.stage(state.checklist[state.completed]) }
                else { body.stage(candidate.plainWords) }
                let before = state.seen, sign = await body.fingerprint()
                let outcome: ExecutionOutcome, final: Bool
                switch await body.act(candidate, span, before, state.again) {
                case .ran(let it, let cannotUndo): outcome = it; final = cannotUndo
                case .stopped: return .over(.cancelled, [])
                case .already:
                    // Not a miss: the step is done, only not twice.
                    said["result"] = "Not run again: this step was already tried in this request. Go on with what is left."
                    results.append(BrainResult(call: call, body: said))
                    broken = true
                    note("already_ran")
                    continue
                }
                guard await body.isCurrent() else { return .over(.cancelled, []) }
                state.steps += 1
                stepped = true
                state.last = (key, before)
                // A send or a delete is over with its first try. A change on the screen does not prove it, and no later step
                // makes up for it.
                if final, outcome.result.status != .acknowledged || outcome.verification.outcome == .failed {
                    note("failed:final")
                    return .over(.failed("“\(candidate.plainWords)” didn’t happen."), [])
                }
                if final, outcome.verification.outcome != .verified, candidate.brainInput == nil {
                    note("not_checked")
                    return .over(.notChecked, [])
                }
                guard outcome.result.status == .acknowledged else {
                    missed = outcome.result.detail
                    said["result"] = .string("Not done. " + BrainFacts.clip(outcome.result.detail, 160))
                    broken = true
                    note("not_sent")
                    break
                }
                if let field = candidate.writingField(in: before) { state.written.insert(field) }
                if candidate.brainInput == .writing {
                    state.draftWritten = true
                    if let id = candidate.targetElementId, let target = before.element(id: id) { state.draftTargets.append(target) }
                }
                state.did.append(.string(candidate.plainWords))
                if body.dry { said["result"] = "Shown to the person."; note("shown"); break }
                let pace = Self.pace(candidate.action)
                await settle(quiet: pace.quiet, limit: pace.limit, from: sign)
                let there = outcome.verification.outcome == .unknown ? await body.arrived() : nil
                state.adrift = there == false
                guard await body.isCurrent() else { return .over(.cancelled, []) }
                let look = await see()
                guard case .screen(let now, let front) = look else { return .over(await blind(look, ranSome: true), []) }
                state.seen = now; state.front = front
                let moved = !before.sameScreen(as: now)
                if let words {
                    if outcome.verification.outcome == .verified || moved { state.typed.append((words, page)) }
                    let (field, holds, others) = Self.typing(candidate, before, now)
                    if let field { said["typed_into"] = .string(BrainFacts.clip(field, 60)) }
                    if let holds { said["field_now"] = .string(BrainFacts.clip(holds, 120)) }
                    if !others.isEmpty {
                        state.stray = true
                        said["also_changed"] = .array(others.prefix(5).map { .string(BrainFacts.clip($0, 80)) })
                    }
                } else if final || candidate.action == .pressEnter || Self.clears(call) {
                    // Sent or cleared, so the same words may go to the next person or field.
                    state.typed.removeAll()
                }
                if case .gesture(.point(let point, _)) = candidate.brainInput {
                    let maySend = body.goal.range(of: #"(?i)\b(send|submit|post|publish|reply|forward)\b"#, options: .regularExpression) != nil
                    let uncertain = outcome.verification.outcome != .verified && !moved
                    state.points.append((before.app.bundleId, point, before, maySend || uncertain, uncertain))
                }
                // Only evidence that it did not happen is a failure. Nothing to see is "not checked".
                if outcome.verification.outcome == .failed {
                    if final { return .over(.notChecked, []) }
                    missed = "“\(candidate.plainWords)” didn’t happen."
                    said["result"] = "It did not happen."
                    broken = true
                    note("failed:" + outcome.verification.evidence.rawValue)
                } else if state.adrift {
                    said["result"] = "Sent, but what it opens was not seen to be there. Look again before the next step."
                    broken = true
                    note("adrift")
                } else if outcome.verification.outcome == .verified || there == true || moved {
                    said["result"] = "Done."
                    state.checked = state.unknownPresses.isEmpty
                    note("verified")
                } else {
                    said["result"] = "Sent, but nothing changed on the screen that SpaceWalk can see."
                    state.checked = false
                    if let control { state.unknownPresses.append((window, control, pressed)) }
                    // What comes next was planned for a screen that may not be there.
                    broken = !Self.mayRepeat(candidate.action) && candidate.targetElementId != nil
                    note("unseen")
                }
                said["screen"] = .object(BrainFacts.screen(now, front: front, before: before))
                if wantsPicture(now) { await show(&state, front) }
            }

            if let missed {
                state.misses += 1
                state.lookedAfterMiss = false
                state.missed = missed
                if state.misses >= 3 {
                    results.append(BrainResult(call: call, body: said))
                    return .over(.failed(Self.line(missed) ?? missed), [])
                }
                said["advice"] = "Try a different way now."
            } else if !broken, stepped {
                state.misses = 0; state.missed = nil
                if state.completed < state.checklist.count {
                    state.completed += 1
                    BrainDisplay.update?("", state.checklist, state.completed)
                }
            }
            results.append(BrainResult(call: call, body: said))
        }
        // Only the last screen matters, and every token of it is billed again on each later turn.
        if let last = results.lastIndex(where: { $0.body["screen"] != nil }) {
            for i in results.indices where i != last { results[i].body["screen"] = nil }
        }
        if let picture, !results.isEmpty { results[results.count - 1].picture = picture }
        return .answer(results)
    }

    // MARK: Pictures

    /// Names and text are faster. A picture goes along by itself only when they cannot be enough: next to nothing on the
    /// screen has a name, or the person asks how something looks. Otherwise the model asks for one with `look`.
    private func wantsPicture(_ o: Observation) -> Bool {
        let every = [Element.closeWindowLabel, "close", "minimize", "minimise", "zoom", "full screen"]
        let named = o.elements.filter { $0.fromPixels != true && $0.role != "text" && !$0.secure && !$0.text.isEmpty && !every.contains($0.text.lowercased()) }
        if named.count < 2 { return true }
        return body.goal.range(of: #"(?i)\b(colou?rs?|picture|image|photo|chart|graph|diagram|drawing|icon|logo|map|looks? like|how .{1,40} looks?|what .{1,40} looks?)\b"#,
                               options: .regularExpression) != nil
    }

    /// Controls with one name, and the request has a word of it: without the picture the first press is only sent back.
    private func namesShared(_ o: Observation) -> Bool {
        let names = o.elements.filter { $0.fromPixels != true && $0.role != "text" && !$0.secure }.map { BrainHands.fold(BrainHands.label($0.text)) }
        let shared = Set(Dictionary(grouping: names, by: { $0 }).filter { $0.value.count > 1 }.keys.flatMap { $0.split(separator: " ") })
        let common: Set<Substring> = ["this", "that", "with", "from", "into", "your", "more", "open", "show", "then", "have"]
        return BrainHands.fold(body.goal).split(separator: " ").contains { $0.count > 3 && !common.contains($0) && shared.contains($0) }
    }

    // MARK: Typing

    /// The words a step types, in a form that can be compared.
    private static func words(_ c: Candidate) -> String? {
        guard case .typeText(let text, _) = c.action else { return nil }
        return BrainHands.fold(text)
    }

    /// The person said the words more than once, or asked for several places.
    private func repeats(_ words: String) -> Bool {
        let goal = " " + BrainHands.fold(body.goal) + " "
        if !words.isEmpty, goal.components(separatedBy: " " + words + " ").count > 2 { return true }
        return goal.range(of: " (both|each|every|all|also|too|again|same|twice|as well) ", options: .regularExpression) != nil
    }

    private static func clears(_ call: BrainCall) -> Bool {
        switch call.name {
        case "shortcut": ["delete", "backspace", "cmd+x", "cmd+z"].contains(call.string("keys") ?? "")
        case "command": call.string("words")?.lowercased().contains("undo") == true
        default: false
        }
    }

    /// The field that was typed in, what it holds now, and other fields that held something else before. Fields are
    /// compared in their order, and not at all when some came or went.
    private static func typing(_ c: Candidate, _ before: Observation, _ now: Observation) -> (field: String?, holds: String?, others: [String]) {
        let was = before.elements.filter { $0.editable && !$0.secure }, fields = now.elements.filter { $0.editable && !$0.secure }
        let target = c.targetElementId.flatMap { id in was.firstIndex { $0.id == id } }
        let name = target.map { was[$0].text } ?? now.focusedField.flatMap { $0.label ?? $0.placeholder }
        let focused = now.focusedField.flatMap { $0.secure ? nil : $0.valuePreview }
        guard was.count == fields.count else { return (name, focused, []) }
        let changed = fields.indices.filter { fields[$0].text != was[$0].text }
        let mine = target ?? (changed.count == 1 ? changed.first : nil)
        // Without a target and with several changed, the one with the caret cannot be told from the rest by name alone.
        let others = changed.filter { $0 != mine && fields[$0].text != name }.map { fields[$0].text }
        return (name, focused ?? mine.map { fields[$0].text }, target == nil && changed.count < 2 ? [] : others)
    }

    /// Scrolling, going back and Escape are asked for again on purpose. Enter is not: it may have sent something.
    private static func mayRepeat(_ action: Action) -> Bool {
        switch action {
        case .scroll, .goBack, .pressEscape, .workflow, .openApp: true
        default: false
        }
    }

    // MARK: Waiting

    /// How long the screen must rest after a change, and the most it gets. From Spacedive's Agent (MIT, see NOTICES.md).
    private static func pace(_ action: Action) -> (quiet: Double, limit: Double) {
        switch action {
        case .pressEnter: (0.4, 1.5)
        case .openApp, .openSite, .webSearch, .openFile, .openFolder, .spotifySearch, .appleMusicSearch: (0.5, 1.8)
        case .goBack, .workflow: (0.35, 1.2)
        case .clickElement, .typeText, .pressEscape, .menuItem: (0.2, 0.7)
        default: (0.15, 0.35)
        }
    }

    /// Until the screen has changed and then rested, or the limit.
    private func settle(quiet: Double, limit: Double, from before: Int?) async {
        let end = Mono.now() + limit
        var last = before, since: Double?
        while Mono.now() < end, await body.isCurrent() {
            guard let was = last, let now = await body.fingerprint() else {
                try? await Task.sleep(for: .seconds(min(quiet, max(0, end - Mono.now()))))
                return
            }
            if now != was { last = now; since = Mono.now() }
            else if let since, Mono.now() - since >= quiet { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// One short line for the notch.
    static func line(_ text: String?) -> String? {
        let one = (text ?? "").split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return one.isEmpty ? nil : BrainFacts.clip(one, 120)
    }
}

private extension Frame {
    func holds(_ p: ScreenPoint) -> Bool { p.x >= x && p.x <= x + width && p.y >= y && p.y <= y + height }
}
