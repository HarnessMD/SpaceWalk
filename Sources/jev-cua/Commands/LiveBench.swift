import Foundation
import JevCore
import JevMac

/// `jev-cua live-bench [--model D] [--word-ms N] [--json]`: live mode in a dry run. Spoken requests are streamed into the
/// `ContextStore` a word at a time, as the recognizer gives them, through the real `LiveDecisionLoop` and the trained
/// picker. Nothing is looked at on screen, clicked or sent: a request "runs" by being decided. It prints, per request,
/// whether its leading clause started early and when, and the time from the key coming up to the decision.
///
/// `--check` runs the guards alone (clauses, privacy on write), with no model.
enum LiveBench {
    static let phrases: [(words: String, keysHeld: Bool)] = [
        ("open chrome and google desk lamps", true),
        ("switch to finder and open downloads", true),
        ("open safari then search for weather in pune", true),
        ("open a new tab and go to github dot com", true),
        ("open a new tab and go to github dot com", false),
        ("open terminal and type ls", true),
        ("google desk lamps", true),
        ("open notes", true),
        ("delete the last email and open mail", true),
        ("pls open the calender and make event tomorrow 5 pm", true),
    ]

    static func run(_ args: Args) async throws {
        if args.flag("check") { return try check() }
        let wordMs = Int(args.string("word-ms") ?? "") ?? 150
        var config = PickerConfig.resolve()
        if let dir = args.string("model") { config.directory = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath, isDirectory: true) }
        let picker: CoreMLCommandPicker? = config.isInstalled ? try CoreMLCommandPicker(config: config) : nil
        picker?.prewarm()
        if picker == nil { print("no picker model in \(config.directory.path): nothing starts early, final words go on as before") }
        let apps = InstalledApps.entries()
        var releaseToDecision: [Double] = [], early: [Double] = []
        for phrase in phrases {
            let store = ContextStore()
            // A screen the feed would have written at key-down: Finder in front, its walk 40 ms later.
            let finder = AppIdentity(name: "Finder", bundleId: "com.apple.finder", pid: 1)
            store.write(front: LiveFront(app: finder, windowTitle: "Downloads", focusedRole: "AXList"))
            store.write(tree: Observation(snapshotId: "s-bench", takenAt: Mono.now(), app: finder, focusedField: nil, elements: [], truncated: false, tookMs: 40))
            let sent = Sent()
            let held = phrase.keysHeld
            let loop = LiveDecisionLoop(store: store, picker: picker, apps: apps, keysHeld: { held }) { request in
                // The dry run's request: the picker decides on the words that went, as the panel would first.
                let start = Mono.now()
                let decision: String
                if let picker, let r = try? picker.pick(request.words) {
                    decision = PickerPolicy.decide(r, schema: picker.schema, catalog: .shared, resolver: SlotResolver(apps: apps)).token + ":" + r.bestId
                } else { decision = "no_model" }
                let now = Mono.now()
                await sent.add(request, sentAt: start, decidedAt: now, decision: decision)
                // An early step "runs" for 300 ms (an app launch on screen takes longer; the rest waits for it either way).
                if request.early { try? await Task.sleep(for: .milliseconds(300)) }
            }
            await loop.start()
            await loop.begin()
            var text = ""
            for word in phrase.words.split(separator: " ") {
                text += (text.isEmpty ? "" : " ") + word
                store.write(words: text, isFinal: false)
                try? await Task.sleep(for: .milliseconds(wordMs))
            }
            let release = Mono.now()
            let timeline = RequestTimeline(origin: release, source: .hold)
            RequestTimeline.$current.withValue(timeline) { loop.final(phrase.words) }
            // Wait for the request (or the rest of it) to be decided.
            var waited = 0
            while waited < 400, await !sent.finished(after: release) { try? await Task.sleep(for: .milliseconds(10)); waited += 1 }
            await loop.stop()
            let all = await sent.all
            let firstEarly = all.first { $0.request.early }
            let afterRelease = all.first { !$0.request.early && $0.sentAt >= release }
            let r2d = afterRelease.map { ($0.decidedAt - release) * 1000 }
            if let r2d { releaseToDecision.append(r2d) }
            if let e = firstEarly { early.append((e.decidedAt - release) * 1000) }
            let line: [String: JSONValue] = [
                "words": .string(phrase.words), "keys_held": .bool(held),
                "early": firstEarly.map { .string($0.decision) } ?? .null,
                "early_decided_ms": firstEarly.map { .number((($0.decidedAt - release) * 1000).rounded()) } ?? .null,
                "rest": afterRelease.map { .string($0.request.words) } ?? .null,
                "release_to_decision_ms": r2d.map { .number(($0 * 10).rounded() / 10) } ?? .null,
                "decision": afterRelease.map { .string($0.decision) } ?? .null,
            ]
            print(String(decoding: try JSONEncoder.sorted.encode(line), as: UTF8.self))
        }
        func median(_ v: [Double]) -> String { v.isEmpty ? "-" : String(format: "%.1f", v.sorted()[v.count / 2]) }
        print("summary: \(phrases.count) requests, word every \(wordMs) ms; release->decision median \(median(releaseToDecision)) ms, max \(releaseToDecision.max().map { String(format: "%.1f", $0) } ?? "-") ms; early starts \(early.count), decided \(median(early)) ms before release (median)")
    }

    private actor Sent {
        struct Entry { var request: LiveDecisionLoop.Request; var sentAt: Double; var decidedAt: Double; var decision: String }
        var all: [Entry] = []
        func add(_ r: LiveDecisionLoop.Request, sentAt: Double, decidedAt: Double, decision: String) { all.append(Entry(request: r, sentAt: sentAt, decidedAt: decidedAt, decision: decision)) }
        func finished(after release: Double) -> Bool { all.contains { !$0.request.early && $0.sentAt >= release } || all.last.map { $0.request.early && Mono.now() - release > 2 } == true }
    }

    /// The guards on their own, without a model: where a clause ends, and what the store keeps from a protected screen.
    static func check() throws {
        var failures: [String] = []
        func expect(_ ok: Bool, _ what: String) { if !ok { failures.append(what) } }
        expect(EarlyStart.leadingClause("open chrome and")?.clause == nil, "a trailing 'and' is no clause yet")
        expect(EarlyStart.leadingClause("open chrome and google desk lamps").map { $0.clause == "open chrome" && $0.rest == "google desk lamps" } == true, "clause + rest")
        expect(EarlyStart.leadingClause("open notes and reminders") == nil, "'and' without a verb is one clause")
        expect(EarlyStart.leadingClause("google desk lamps") == nil, "one clause")
        let store = ContextStore()
        let safari = AppIdentity(name: "Safari", bundleId: "com.apple.Safari", pid: 7)
        store.write(front: LiveFront(app: safari, windowTitle: "Bank — Private", focusedRole: "AXTextField", privateWindow: true))
        expect(store.snapshot().front?.windowTitle == nil && store.snapshot().withheld == "private_window", "private window title dropped")
        expect(store.snapshot().screenContext() == nil, "no context from a private window")
        var seen = Observation(snapshotId: "s1", takenAt: Mono.now(), app: safari, focusedField: nil,
                               elements: [Element(id: "e01", role: "textbox", text: "secret", where: "center", editable: true, secure: true, frame: Frame(x: 0, y: 0, width: 10, height: 10))],
                               pageHost: "bank.example", truncated: false, tookMs: 1)
        seen.texts = [TextLine(text: "hunter2", confidence: 1, frame: Frame(x: 2, y: 2, width: 4, height: 4))]
        store.write(tree: seen)
        let kept = store.snapshot().tree
        expect(kept?.elements.isEmpty == true && kept?.texts.isEmpty == true && kept?.pageHost == nil, "private window's tree emptied")
        let notes = AppIdentity(name: "Notes", bundleId: "com.apple.Notes", pid: 8)
        store.write(front: LiveFront(app: notes, windowTitle: "Groceries", focusedRole: "AXTextArea"))
        var login = seen; login.app = notes; login.pageHost = nil
        login.elements.append(Element(id: "e02", role: "button", text: "Sign in", where: "center", editable: false, secure: false, frame: Frame(x: 50, y: 50, width: 10, height: 10)))
        store.write(tree: login)
        expect(store.snapshot().tree?.elements.map(\.id) == ["e02"] && store.snapshot().tree?.texts.isEmpty == true, "password field and text over it dropped")
        expect(store.snapshot().screenContext()?.editableFocus == true, "context from a fresh, open front app")
        store.write(front: LiveFront(app: AppIdentity(name: "1Password", bundleId: "com.1password.1password", pid: 9), windowTitle: "Vault"))
        expect(store.snapshot().front?.windowTitle == nil && store.snapshot().withheld == "blocked_app", "blocked app keeps only its name")
        if failures.isEmpty { print("live-bench check: all guards hold") }
        else { throw UsageError("Failed: " + failures.joined(separator: "; ")) }
    }
}

private extension JSONEncoder {
    static var sorted: JSONEncoder { let e = JSONEncoder(); e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]; return e }
}
