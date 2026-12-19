import Foundation
import JevCore
import JevMac
import Synchronization

/// `jev-cua brain-trial`: 20 two and three step requests through the real typed loop and live brain, on screens that
/// exist in memory only. Nothing of this Mac is looked at or clicked. Without `--real` a fake model on 127.0.0.1 plays
/// the right steps, which proves the screens and the scoring. With `--real --max-usd N` the saved keys are used.
enum BrainTrial {
    /// More than one turn of any of the models can cost, so the turn that is under way at the stop fits under the limit.
    private static let margin = 0.25

    static func run(_ args: Args) async throws {
        let real = args.flag("real"), asked = args.string("model") ?? "all"
        let models = asked == "all" ? LiveSession.trialModels : LiveSession.trialModels.filter { $0 == asked }
        guard !models.isEmpty else { throw UsageError("--model is one of: all, " + LiveSession.trialModels.joined(separator: ", ")) }
        var limit = 5.0
        if real {
            guard let most = args.string("max-usd").flatMap(Double.init), most > margin, most <= 5 else {
                throw UsageError("--real spends money: give --max-usd, over \(margin) and up to 5")
            }
            limit = most
        }
        // One limit over all models. The date stands still, so midnight does not start a new allowance.
        let today = Date()
        let costs = HostedCostTracker(dailyCapCents: Int(((limit - margin) * 100).rounded(.down)), now: { today })
        let store = KeychainCredentialStore()
        print(real ? "real run · stops before $\(String(format: "%.2f", limit)) in all" : "rehearsal · a fake model on this Mac, so the times and dollars mean nothing")
        let jobs = real ? Job.actions : Job.questions + Job.actions
        var voices: [String: Data] = [:]
        for job in jobs { voices[job.words] = try speak(job.words) }

        var problems: [String] = []
        for model in models {
            let brain: LiveSession, server: FakeModel?
            if real {
                guard await store.hasKey(for: LiveSession.backend(of: model)) else { print("\n\(model): no saved key, left out"); continue }
                brain = LiveSession.trial(model: model, store: store, costs: costs); server = nil
            } else {
                let openAI = LiveSession.backend(of: model) == .gpt6Luna
                let fake = FakeModel(openAI: openAI, together: false, drop: false, slow: false, wrong: false,
                                     scripts: Dictionary(uniqueKeysWithValues: jobs.map { ($0.words, $0.script) }))
                brain = LiveSession.rehearsal(port: try await fake.start(), openAI: openAI, costs: costs, model: model); server = fake
            }
            print("\n\(model)")
            let before = await costs.snapshot().dailySpendUSD
            var opens: [Double] = []
            for _ in 0..<3 {
                await brain.reset()
                await brain.warm()
                let ms = await brain.openMs
                if ms > 0 { opens.append(ms) }
            }
            guard !opens.isEmpty else { print("  it did not connect"); problems.append(model + " did not connect"); continue }

            var first: [Double] = [], steps: [Double] = [], finished = 0, falseDone = 0, falseFailed = 0, ran = 0, reached = 0, limited = false
            for (i, job) in jobs.enumerated() {
                // A turn is refused once its estimate does not fit, so near the limit the next job would only fail.
                if await costs.snapshot().dailySpendUSD > limit - margin - 0.05 { limited = true; break }
                let world = World(job.start), callsBefore = server?.callsSent ?? 0
                let planner = HardPlanner(store: InMemoryCredentialStore(), costs: costs, context: ContextStore(), preferred: { .geminiDecision2 },
                                          front: { world.front }, capture: { _ in nil }, brain: brain, tape: tape(voices[job.words]))
                let loop = TypedLoop(perception: world, decider: BrainCheck.NoDecider(), dryRun: false, notice: { _ in }, hardPlanner: planner, run: { world.act($0.candidate) })
                let start = Mono.now(), timeline = RequestTimeline(origin: start, source: .hold)
                let answer = Mutex("")
                let end = await BrainDisplay.$update.withValue({ text, _, _ in answer.withLock { $0 = text } }) {
                    await RequestTimeline.$current.withValue(timeline) { await loop.start(job.words) }
                }
                ran += 1
                let ms = (Mono.now() - start) * 1000, acts = world.times
                let expectedAnswer = job.script.first?.first?.args["text"]
                let answered = !job.facts.isEmpty || answer.withLock({ $0 }) == expectedAnswer
                let right = world.facts.sorted() == job.facts.sorted() && answered, done = end == .done
                if right, done { finished += 1 }
                if !right, done { falseDone += 1 }
                if right, case .failed = end { falseFailed += 1 }
                if let one = acts.first { first.append((one - start) * 1000) }
                steps += zip(acts.dropFirst(), acts).map { ($0 - $1) * 1000 }
                if let server, server.callsSent > callsBefore { reached += 1 }
                let name = right && done ? "finished" : right ? "right, but ended \(end)" : "WRONG, ended \(end)"
                print(String(format: "  %2d  %@  first %@ ms, %d actions, %.0f ms", i + 1, name, acts.first.map { String(Int(($0 - start) * 1000)) } ?? "–", acts.count, ms))
                if !right { print("      \(job.words)\n      wanted \(job.facts), got \(world.facts)") }
            }
            let spent = await costs.snapshot().dailySpendUSD - before
            print("  jobs finished  \(finished) of \(ran)" + (limited ? " (stopped by the dollar limit, \(jobs.count - ran) not run)" : ""))
            print("  false Done \(falseDone) · false Failed \(falseFailed)")
            print("  first action   median \(middle(first, 0.5)) ms, 95% under \(middle(first, 0.95)) ms")
            print("  time per step  median \(middle(steps, 0.5)) ms, 95% under \(middle(steps, 0.95)) ms")
            print("  cold connection \(middle(opens, 0.5)) ms, median of \(opens.count). A request pays this only if its socket is not open yet")
            print(String(format: "  cost           $%.4f, $%.4f a job", spent, ran > 0 ? spent / Double(ran) : 0))
            if !real {
                if finished < jobs.count { problems.append("\(model): \(finished) of \(jobs.count) finished") }
                if reached < jobs.count { problems.append("\(model): only \(reached) of \(jobs.count) reached the model") }
            }
            await brain.reset()
            if limited { break }
        }
        if real { print(String(format: "\nspent in all $%.4f, counted from the token numbers the providers sent", await costs.snapshot().dailySpendUSD)) }
        guard problems.isEmpty else { throw UsageError("brain-trial: " + problems.joined(separator: "; ")) }
    }

    private static func middle(_ values: [Double], _ share: Double) -> String {
        guard !values.isEmpty else { return "–" }
        let v = values.sorted()
        return String(Int(v[min(v.count - 1, Int((Double(v.count) * share).rounded(.up)) - 1)].rounded()))
    }

    private static func tape(_ pcm: Data?) -> VoiceTape {
        let tape = VoiceTape(), size = VoiceTape.rate / 10 * 2
        guard let pcm, !pcm.isEmpty else { return tape }
        let parts = stride(from: 0, to: pcm.count, by: size).map { pcm.subdata(in: $0..<min($0 + size, pcm.count)) }, now = Mono.now()
        tape.open(at: now - Double(parts.count) * 0.1 - 0.1)
        for (i, part) in parts.enumerated() { tape.add(part, loud: true, at: now - Double(parts.count - 1 - i) * 0.1) }
        return tape
    }

    /// The request in this Mac's own synthetic voice, into a file and never out loud.
    private static func speak(_ words: String) throws -> Data {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("brain-trial-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: file) }
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-o", file.path, "--file-format=WAVE", "--data-format=LEI16@\(VoiceTape.rate)", words]
        try say.run()
        say.waitUntilExit()
        guard say.terminationStatus == 0, let wav = try? Data(contentsOf: file), let at = wav.range(of: Data("data".utf8)), at.upperBound + 4 < wav.count else {
            throw UsageError("this Mac could not make the spoken requests")
        }
        return Data(wav[(at.upperBound + 4)...])
    }
}

/// Made-up apps. A press, a typed text or Enter moves between screens and leaves facts. A job is right when exactly its
/// facts are there: nothing missing, nothing twice, nothing that was not asked for.
private final class World: Perceiving {
    struct Control: Sendable {
        var name: String, role = "button", fact = false
        var to: String?
    }
    struct Screen: Sendable {
        let app: String, title: String
        let controls: [Control]
        /// Where Enter leads from a field.
        var enter: String?
    }
    static func b(_ name: String, to: String? = nil, fact: Bool = true) -> Control { Control(name: name, fact: to == nil && fact, to: to) }
    static func f(_ name: String) -> Control { Control(name: name, role: "textbox") }
    static func t(_ text: String) -> Control { Control(name: text, role: "text") }

    static let screens: [String: Screen] = [
        "list": Screen(app: "Pantry", title: "Shopping", controls: [b("Add item", to: "add"), b("Sort", to: "sort"), b("Share", to: "share"), b("Clear done"),
                                                                    t("Milk"), b("Tick Eggs"), b("Tick Bread"), b("Delete list")]),
        "add": Screen(app: "Pantry", title: "New item", controls: [f("Item name"), b("Save item"), b("Cancel", to: "list")]),
        "sort": Screen(app: "Pantry", title: "Sort by", controls: [Control(name: "By name", fact: true, to: "list"), Control(name: "By date", fact: true, to: "list")]),
        "share": Screen(app: "Pantry", title: "Share with", controls: [b("Sam"), b("Alex"), b("Back", to: "list")]),
        "inbox": Screen(app: "Postbox", title: "Inbox", controls: [b("Rent reminder, Dana", to: "rent"), b("Team lunch, Priya", to: "lunch"), b("Invoice 204, Northwind", to: "invoice"), b("Empty bin")]),
        "rent": Screen(app: "Postbox", title: "Rent reminder", controls: [t("Dana"), b("Star"), b("Archive"), b("Move", to: "folders"), b("Delete")]),
        "lunch": Screen(app: "Postbox", title: "Team lunch", controls: [t("Priya"), b("Star"), b("Archive"), b("Move", to: "folders"), b("Delete")]),
        "invoice": Screen(app: "Postbox", title: "Invoice 204", controls: [t("Northwind"), b("Star"), b("Archive"), b("Move", to: "folders"), b("Delete")]),
        "folders": Screen(app: "Postbox", title: "Move to", controls: [b("Receipts"), b("Travel"), b("Family")]),
        "general": Screen(app: "Tuner", title: "General", controls: [b("Looks", to: "looks"), b("Noises", to: "noises"), b("Safety copy", to: "copy"), t("Version 4")]),
        "looks": Screen(app: "Tuner", title: "Looks", controls: [b("Larger text"), b("Dark colours"), b("Reset all"), b("Back", to: "general")]),
        "noises": Screen(app: "Tuner", title: "Noises", controls: [b("Alert tone", to: "tones"), b("Silence alerts"), b("Back", to: "general")]),
        "tones": Screen(app: "Tuner", title: "Alert tone", controls: [b("Glass"), b("Harp"), b("Drum")]),
        "copy": Screen(app: "Tuner", title: "Safety copy", controls: [t("Safety copy is off"), b("Switch it on"), b("Copy now"), b("Erase copies")]),
        "library": Screen(app: "Jukebox", title: "Library", controls: [f("Find in library"), b("Mixes", to: "mixes"), b("Shuffle everything")], enter: "found"),
        "found": Screen(app: "Jukebox", title: "Results", controls: [b("Blue in Green, Miles Davis", to: "tune"), b("Library", to: "library")]),
        "tune": Screen(app: "Jukebox", title: "Blue in Green", controls: [b("Add to queue"), b("Add to mix", to: "pick"), b("Buy")]),
        "pick": Screen(app: "Jukebox", title: "Add to mix", controls: [b("Dinner"), b("Running")]),
        "mixes": Screen(app: "Jukebox", title: "Mixes", controls: [b("Dinner", to: "dinner"), b("Running", to: "running")]),
        "dinner": Screen(app: "Jukebox", title: "Dinner", controls: [b("Shuffle Dinner"), b("Remove Dinner")]),
        "running": Screen(app: "Jukebox", title: "Running", controls: [b("Shuffle Running"), b("Remove Running")]),
        "trips": Screen(app: "Wander", title: "Trips", controls: [b("New trip", to: "trip"), b("Oslo, March", fact: false)]),
        "trip": Screen(app: "Wander", title: "New trip", controls: [f("Trip name"), f("City"), b("Save trip"), b("Discard")]),
        "shoes": Screen(app: "Cobbler", title: "Shoes", controls: [b("Filters", to: "filters"), t("Trail, £60"), b("Add to basket"), t("Court, £80"), b("Add to basket"), b("Buy now")]),
        "filters": Screen(app: "Cobbler", title: "Filters", controls: [b("Medium"), b("Wide"), b("Blue"), b("Red"), b("Apply")]),
        "loads": Screen(app: "Fetcher", title: "Transfers", controls: [t("Nothing is being fetched"), b("Clear history"), b("Close panel"), b("Cancel all")]),
    ]

    private struct State { var at: String, field: String? = nil, typed: [String: String] = [:], facts: [String] = [], times: [Double] = [], looks = 0 }
    private let state: Mutex<State>
    init(_ start: String) { state = Mutex(State(at: start)) }

    private static func identity(_ s: State) -> AppIdentity {
        let app = screens[s.at]!.app
        return AppIdentity(name: app, bundleId: "example." + app.lowercased(), pid: 4242)
    }
    var front: LiveFront { state.withLock { LiveFront(app: Self.identity($0), windowTitle: Self.screens[$0.at]!.title, focusedRole: $0.field == nil ? nil : "AXTextField") } }
    var facts: [String] { state.withLock { $0.facts } }
    var times: [Double] { state.withLock { $0.times } }

    func observe() async -> Observation {
        state.withLock { s in
            s.looks += 1
            let screen = Self.screens[s.at]!, look = s.looks
            var all: [Element] = screen.controls.enumerated().map { i, c in
                let typed = c.role == "textbox" ? s.typed[c.name] : nil
                var element = Element(id: "\(i)-\(look)", role: c.role, text: typed.map { c.name + ": " + $0 } ?? c.name, where: "center", editable: c.role == "textbox", secure: false,
                                      frame: Frame(x: 10, y: Double(10 + i * 30), width: 160, height: 24))
                // The loop takes a changed control as a change, and plain text alone, which could be a clock, as none.
                if c.fact, s.facts.contains(Self.fact(i, on: screen)) { element.checked = true }
                return element
            }
            // What was done shows, as it would in an app.
            for (i, fact) in s.facts.enumerated() {
                all.append(Element(id: "fact\(i)-\(look)", role: "text", text: "Done: " + fact, where: "bottom-center", editable: false, secure: false,
                                   frame: Frame(x: 10, y: Double(600 + i * 20), width: 160, height: 16)))
            }
            return Observation(snapshotId: "s\(look)", takenAt: Mono.now(), app: Self.identity(s), focusedField: s.field.map { FocusedField(role: "textbox", label: $0) },
                               elements: all, truncated: false, tookMs: 1)
        }
    }
    /// Two controls with one name are told apart by their place.
    private static func fact(_ i: Int, on screen: Screen) -> String {
        let name = screen.controls[i].name, twins = screen.controls.indices.filter { screen.controls[$0].name == name }
        return name + (twins.count > 1 ? " \(twins.firstIndex(of: i)! + 1)" : "")
    }
    func invalidate() async {}
    func fingerprint(app pinned: AppIdentity?) async -> Int? {
        state.withLock { var h = Hasher(); h.combine($0.at); h.combine($0.field); h.combine($0.typed); h.combine($0.facts); return h.finalize() }
    }

    func act(_ c: Candidate) -> ExecutionOutcome {
        state.withLock { s in
            s.times.append(Mono.now())
            let screen = Self.screens[s.at]!
            func control(_ id: String?) -> (Int, Control)? {
                guard let i = id?.split(separator: "-").first.flatMap({ Int($0) }), screen.controls.indices.contains(i) else { return nil }
                return (i, screen.controls[i])
            }
            switch c.action {
            case .clickElement(let id):
                guard let (i, hit) = control(id) else { break }
                s.field = hit.role == "textbox" ? hit.name : nil
                if hit.fact { s.facts.append(Self.fact(i, on: screen)) }
                if let to = hit.to { s.at = to }
            case .typeText(let text, _):
                if let (_, hit) = control(c.targetElementId), hit.role == "textbox" { s.field = hit.name }
                guard let field = s.field else { s.facts.append("typed nowhere"); break }
                s.typed[field] = text
                s.facts.removeAll { $0.hasPrefix(field + " = ") }
                s.facts.append(field + " = " + text.lowercased())
            case .pressEnter:
                if s.field != nil, let to = screen.enter { s.at = to; s.field = nil }
            case .scroll, .pressEscape: break
            default: s.facts.append("unexpected " + c.action.kind)
            }
        }
        return ExecutionOutcome(result: ActionResult(dispatchId: "", status: .acknowledged, detail: "Done.", tookMs: 1),
                                verification: Verification(dispatchId: "", expected: "", observed: "", outcome: .unknown, evidence: .none, nextStep: ""))
    }
}

private struct Job: Sendable {
    let words: String, start: String
    let facts: [String]
    /// The steps the fake model plays in a rehearsal. The real models never see them.
    let script: [[FakeModel.Call]]

    init(_ words: String, _ start: String, _ facts: [String], _ steps: [FakeModel.Call]) {
        self.words = words; self.start = start; self.facts = facts
        script = steps.map { [$0] } + [[FakeModel.Call("finish", ["outcome": "done", "say": "Done."])]]
    }
    private static func c(_ name: String) -> FakeModel.Call { .init("click", ["name": name]) }
    private static func w(_ text: String, _ into: String) -> FakeModel.Call { .init("type_text", ["text": text, "into": into]) }

    init(question: String, answer: String) {
        words = question
        start = "list"
        facts = []
        script = [[FakeModel.Call("answer", ["text": answer])]]
    }

    static let questions: [Job] = [
        Job(question: "What is on my screen?", answer: "A shopping list."),
        Job(question: "Summarise this page", answer: "Shopping list.\nEggs and bread are listed."),
        Job(question: "Can I sort this list?", answer: "Yes, choose Sort."),
        Job(question: "How do I add something?", answer: "Choose Add item."),
        Job(question: "Is bread on the list?", answer: "Yes."),
        Job(question: "Where do I share this?", answer: "Choose Share."),
        Job(question: "What groceries can you see?", answer: "Eggs and bread."),
        Job(question: "Are eggs listed?", answer: "Yes, eggs are listed."),
        Job(question: "Which button adds groceries?", answer: "Add item."),
        Job(question: "Read the first item", answer: "Eggs."),
    ]

    static let actions: [Job] = [
        Job("put oat milk on this shopping list and save it", "list", ["Item name = oat milk", "Save item"], [c("Add item"), w("oat milk", "Item name"), c("Save item")]),
        Job("get this list in order of name and then clear the done ones", "list", ["By name", "Clear done"], [c("Sort"), c("By name"), c("Clear done")]),
        Job("tick off the eggs and the bread here and let sam see the list", "list", ["Tick Eggs", "Tick Bread", "Sam"], [c("Tick Eggs"), c("Tick Bread"), c("Share"), c("Sam")]),
        Job("find the one about lunch from priya and put a star on it", "inbox", ["Star"], [c("Team lunch"), c("Star")]),
        Job("get the invoice out of here and into receipts", "inbox", ["Receipts"], [c("Invoice 204"), c("Move"), c("Receipts")]),
        Job("go into the one about rent, give it a star and archive it", "inbox", ["Star", "Archive"], [c("Rent reminder"), c("Star"), c("Archive")]),
        Job("I want larger text and dark colours in here", "general", ["Larger text", "Dark colours"], [c("Looks"), c("Larger text"), c("Dark colours")]),
        Job("make the alerts in this app go silent", "general", ["Silence alerts"], [c("Noises"), c("Silence alerts")]),
        Job("I would like the alert tone in here to be harp", "general", ["Harp"], [c("Noises"), c("Alert tone"), c("Harp")]),
        Job("if the safety copy is off, get it switched on and make one now", "general", ["Switch it on", "Copy now"], [c("Safety copy"), c("Switch it on"), c("Copy now")]),
        Job("look in this library for blue in green and put it in the queue", "library", ["Find in library = blue in green", "Add to queue"],
            [w("blue in green", "Find in library"), .init("press_key", ["key": "enter"]), c("Blue in Green"), c("Add to queue")]),
        Job("look in this library for blue in green and have it in my dinner mix", "library", ["Find in library = blue in green", "Dinner"],
            [w("blue in green", "Find in library"), .init("press_key", ["key": "enter"]), c("Blue in Green"), c("Add to mix"), c("Dinner")]),
        Job("in my mixes get the running one and shuffle it", "library", ["Shuffle Running"], [c("Mixes"), c("Running"), c("Shuffle Running")]),
        Job("start a new trip here called lisbon spring and save it", "trips", ["Trip name = lisbon spring", "Save trip"], [c("New trip"), w("lisbon spring", "Trip name"), c("Save trip")]),
        Job("this trip has the name harbour week and the city is porto, then save it", "trip", ["Trip name = harbour week", "City = porto", "Save trip"],
            [w("harbour week", "Trip name"), w("porto", "City"), c("Save trip")]),
        Job("narrow these shoes to medium and blue and apply it", "shoes", ["Medium", "Blue", "Apply"], [c("Filters"), c("Medium"), c("Blue"), c("Apply")]),
        Job("put the court shoes in the basket but do not buy anything, then narrow the rest to wide ones", "shoes", ["Add to basket 2", "Wide", "Apply"],
            [.init("click", ["name": "Add to basket", "which": "2"]), c("Filters"), c("Wide"), c("Apply")]),
        Job("if nothing is being fetched, clear the history and have the panel closed", "loads", ["Clear history", "Close panel"], [c("Clear history"), c("Close panel")]),
        Job("give the invoice a star and then have it under travel", "inbox", ["Star", "Travel"], [c("Invoice 204"), c("Star"), c("Move"), c("Travel")]),
        Job("have rye bread put on this list, save it and nothing else", "list", ["Item name = rye bread", "Save item"], [c("Add item"), w("rye bread", "Item name"), c("Save item")]),
    ]
}
