import AppKit
import Foundation
import JevCore
import JevMac

/// `jev-cua perceive`: the merged element list, live or over recorded screens. Read-only.
enum PerceiveCommand {
    static func run(_ args: Args) async throws {
        if let dir = args.string("fixtures") { return try fixtures(URL(filePath: dir), accurate: args.flag("accurate") ? true : args.flag("fast") ? false : nil, verbose: args.flag("verbose")) }
        guard Permissions.accessibility() == .authorized else { throw UsageError("accessibility permission not granted for this process") }
        let pixels = !args.flag("no-text")      // --no-text: accessibility only, as the decision loop has it
        guard !pixels || Permissions.screenRecording() == .authorized else { throw UsageError("screen recording permission not granted for this process") }
        var app: NSRunningApplication?
        if let name = args.string("app") {
            app = NSWorkspace.shared.runningApplications.first { ($0.localizedName ?? "").caseInsensitiveCompare(name) == .orderedSame || $0.bundleIdentifier == name }
            guard app != nil else { throw UsageError("\(name) is not running") }
        }
        if let dir = args.string("record") {
            guard let app = app ?? NSWorkspace.shared.frontmostApplication else { throw UsageError("no app in front") }
            let name = args.string("name") ?? (app.localizedName ?? "screen").lowercased().replacingOccurrences(of: " ", with: "-")
            try await ScreenFixture.record(app: app, name: name, to: URL(filePath: dir))
            print("recorded \(name)")
            return
        }
        if let hidden = args.string("check-hidden") { return try await checkHidden(hidden, seen: args.string("check-seen"), seconds: args.int("seconds", default: 6)) }
        guard app == nil else { throw UsageError("--app goes with --record; the live list is always the front app") }
        let reader = pixels ? ScreenReader() : nil
        let perception = MacPerception(screen: reader)
        try await reader?.capture.start()
        for _ in 0..<max(1, args.int("seconds", default: 2)) {
            try await Task.sleep(for: .seconds(1))
            await perception.invalidate()
            let o = await perception.observe()
            if args.flag("json") {
                let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                print(String(decoding: try encoder.encode(o), as: UTF8.self))
            } else {
                let text = await perception.lastTextMs.map { "\(Int($0)) ms" } ?? "not read"
                print("# \(o.app.name): \(o.elements.count) elements in \(Int(o.tookMs)) ms, text \(text), memory \(MemoryBudget.footprint() / 1_048_576) MB, highest \(MemoryBudget.peak() / 1_048_576) MB")
                for e in o.elements { print("\(e.id)  \(e.role) '\(e.text)' (\(e.where))\(e.fromPixels == true ? " [pixels]" : "")") }
            }
        }
        guard let reader else { return }
        let stats = reader.capture.stats, held = reader.capture.ring.byteCount
        await reader.capture.stop()
        print("# frames kept \(stats.kept), dropped \(stats.dropped), held at the end \(held / 1_048_576) MB")
    }

    /// Live check of the blackout rules, for a test Mac: `hidden` is a word that only a private window
    /// shows. It must be on screen when nothing is blacked out (or the check means nothing), in no
    /// frame that is kept otherwise, and in no element. `seen` must be in a kept frame.
    static func checkHidden(_ hidden: String, seen: String?, seconds: Int) async throws {
        let began = Mono.now()
        func stage(_ name: String) { print("CHECK at \(Int(Mono.now() - began)) s: \(name)"); fflush(stdout) }
        // Frames are collected first and read afterwards: reading takes longer than the gap between frames.
        func frames(_ blackout: Blackout) async throws -> (all: [ScreenFrame], stats: ScreenCapture.Counts) {
            let capture = ScreenCapture(blackout: blackout, framesPerSecond: 2)
            try await capture.start()
            var all: [ScreenFrame] = []
            let end = Mono.now() + Double(seconds)
            while Mono.now() < end {
                try await Task.sleep(for: .milliseconds(250))
                let last = all.last?.takenAt ?? 0
                all += capture.ring.all.filter { $0.takenAt > last }
            }
            let stats = capture.stats
            await capture.stop()
            return (all, stats)
        }
        func text(_ f: ScreenFrame) throws -> String {
            try TextReader.read(f.image, display: f.display, region: f.display, accurate: true).map(\.text).joined(separator: " ").lowercased()
        }
        stage("capture with nothing blacked out")
        let open = try await frames(Blackout(apps: [], titleTerms: []))
        stage("capture with the blackout, \(open.all.count) frames before")
        let kept = try await frames(Blackout())
        stage("read the frames, \(kept.all.count) kept")
        let shown = try open.all.reversed().contains { try text($0).contains(hidden.lowercased()) }
        let keptText = try kept.all.map(text).joined(separator: " ")
        stage("read the window in front")
        let o = await MacPerception().observe()
        var read: [String] = []
        for e in o.elements + o.offscreen + o.withheld { read.append(e.text) }
        for m in o.menus { read.append(m.path) }
        if let host = o.pageHost { read.append(host) }
        let everything = read.joined(separator: " ").lowercased()
        func has(_ text: String, _ word: String) -> Bool { text.contains(word.lowercased()) }
        print("CHECK front \(o.app.name): \(o.elements.count) elements, \(o.menus.count) menu items; frames kept \(kept.stats.kept), dropped \(kept.stats.dropped)")
        var failed = false
        func check(_ name: String, _ ok: Bool) {
            print("CHECK \(ok ? "pass" : "FAIL")  \(name)")
            if !ok { failed = true }
        }
        check("control: the private word is on screen", shown)
        check("no kept frame shows it", !kept.all.isEmpty && !has(keptText, hidden))
        if let seen { check("the ordinary word is in a kept frame", has(keptText, seen)) }
        check("nothing was read from the window in front", o.elements.isEmpty && o.menus.isEmpty && o.pageHost == nil)
        check("no element holds the private word", !has(everything, hidden))
        if failed { throw UsageError("blackout check failed") }
    }

    static func fixtures(_ directory: URL, accurate: Bool?, verbose: Bool) throws {
        var total = ScreenFixture.Quality(), times: [Double] = []
        print("screen | controls (no label) | text: reported + from pixels | window text in list | found by recognition alone | text ms")
        func row(_ name: String, _ q: ScreenFixture.Quality, _ ms: Double) {
            print("\(name) | \(q.controls) (\(q.unlabelled)) | \(q.reported) + \(q.fromPixels) | \(q.inList)/\(q.texts) | \(q.recognised)/\(q.texts) | \(Int(ms))")
        }
        for f in try ScreenFixture.loadAll(in: directory) {
            let (elements, lines, ocrMs) = f.read(accurate: accurate), q = f.quality(elements, lines: lines ?? [])
            times.append(ocrMs)
            row(f.name, q, ocrMs)
            if verbose {
                for e in elements { print("    \(e.role) '\(e.text)'\(e.fromPixels == true ? " [pixels]" : "")") }
                if !q.missing.isEmpty { print("    missing: \(q.missing.prefix(12))") }
            }
            total.controls += q.controls; total.unlabelled += q.unlabelled; total.reported += q.reported; total.fromPixels += q.fromPixels
            total.texts += q.texts; total.inList += q.inList; total.recognised += q.recognised
        }
        row("total, median time", total, times.sorted()[times.count / 2])
        print("memory: highest \(MemoryBudget.peak() / 1_048_576) MB of \(MemoryBudget.processBytes / 1_048_576) MB allowed")
    }
}
