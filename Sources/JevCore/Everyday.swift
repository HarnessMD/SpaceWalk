import Foundation

extension StepCandidates {
    public static func mayClose(_ bundle: String) -> Bool {
        let id = bundle.lowercased()
        return !id.isEmpty && id != "com.apple.finder" && id != "io.github.harnessmd.spacewalk"
            && !Config.denyApps.contains { $0.lowercased() == id }
            && !LockedListGate.shellApps.contains(id) && !LockedListGate.systemApps.contains(id)
    }

    /// Prefer a whole name or alias. Accept a shortened name only for one distinct app.
    static func namedApps(_ target: [String], in apps: [Config.AppEntry]) -> [Config.AppEntry] {
        guard !target.isEmpty else { return [] }
        let exact = apps.filter { app in
            ([app.name] + app.spoken.components(separatedBy: ", ")).contains { tokens($0) == target }
        }
        if !exact.isEmpty { return exact }
        guard target.joined().count >= 4 else { return [] }
        return apps.filter { app in
            let name = tokens(app.name)
            return name.suffix(target.count).elementsEqual(target) || name.joined() == target.joined()
        }
    }

    static func openRequest(_ raw: String, apps: [Config.AppEntry]) -> Action? {
        let words = tokens(SpokenCommand.shortcut(raw))
        let start = words.starts(with: ["switch", "to"]) || words.starts(with: ["go", "to"])
        guard start || ["open", "launch"].contains(words.first ?? "") else { return nil }
        let target = Array(words.dropFirst(start ? 2 : 1))
        let matches = namedApps(target, in: Config.apps + apps)
        guard let app = matches.first, !app.bundleId.isEmpty,
              matches.allSatisfy({ $0.bundleId.lowercased() == app.bundleId.lowercased() }) else { return nil }
        return .openApp(bundleId: app.bundleId, name: app.name)
    }

    enum CloseTarget {
        case app(Config.AppEntry)
        case unavailable(String)
    }

    /// nil leaves dialogs, sidebars, tabs and other controls to normal grounding.
    static func closeTarget(_ raw: String, apps: [Config.AppEntry], screen: Observation) -> CloseTarget? {
        var words = tokens(SpokenCommand.shortcut(raw))
        if words.first == "please" { words.removeFirst() }
        guard let verb = words.first, ["close", "quit"].contains(verb) else { return nil }
        if words.last == "please" { words.removeLast() }
        let inFront = words.suffix(2).elementsEqual(["in", "front"])
        let target = Array(words.dropFirst().dropLast(inFront ? 2 : 0))
        guard !target.isEmpty, !target.contains("window"), !target.contains("tab") else { return nil }
        let front = Config.AppEntry(option: "", name: screen.app.name, bundleId: screen.app.bundleId, spoken: "")
        let spaceWalk = Config.AppEntry(option: "", name: "SpaceWalk", bundleId: "io.github.harnessmd.spacewalk", spoken: "space walk")
        // Keep exact names intact, including apps whose names start with “The”.
        var short = target
        if short.first == "the" { short.removeFirst() }
        if short.last == "app" { short.removeLast() }
        let catalog = Config.apps + apps + [front, spaceWalk]
        var matches = namedApps(target, in: catalog)
        if matches.isEmpty, short != target { matches = namedApps(short, in: catalog) }
        guard !matches.isEmpty else { return nil }
        let eligible = inFront ? matches.filter { $0.bundleId == screen.app.bundleId } : matches
        guard let app = eligible.first else {
            return .unavailable("That app isn’t in front. Bring it forward and try again.")
        }
        guard eligible.allSatisfy({ $0.bundleId.lowercased() == app.bundleId.lowercased() }) else {
            let names = Set(matches.map(\.name)).sorted()
            if names.count == 1 {
                return .unavailable("Several apps have that name. Bring one forward and say “quit \(app.name) in front”.")
            }
            return .unavailable("Which app should I quit? Say “quit” and its full name, such as " + names.prefix(2).joined(separator: " or ") + ".")
        }
        return .app(app)
    }

    static func closeRequest(_ raw: String, apps: [Config.AppEntry], screen: Observation) -> [Candidate]? {
        guard let target = closeTarget(raw, apps: apps, screen: screen) else { return nil }
        guard case .app(let app) = target, mayClose(app.bundleId) else { return [] }
        return [quitCandidate(app, on: screen)]
    }

    static func quitCandidate(_ app: Config.AppEntry, on screen: Observation) -> Candidate {
        Candidate(id: "c01", snapshotId: screen.snapshotId,
                  action: .closeApp(bundleId: app.bundleId, name: app.name),
                  expectedPostcondition: "\(app.name) is no longer running")
    }

    /// A single named app needs no hosted decision. Execution still goes through the gate.
    static func localClose(_ batch: DecisionBatch) -> StepDecisions? {
        guard batch.candidates.count == 1, let candidate = batch.candidates.first,
              case .closeApp = candidate.action else { return nil }
        let yes = BoolDecision(value: true, p: 1)
        return StepDecisions(snapshotId: batch.snapshotId, intentEpoch: batch.intentEpoch,
                             forMe: yes, requestComplete: yes,
                             action: .candidate(id: candidate.id), actionP: 1,
                             risk: RiskDecision(level: .low, score: 0),
                             taskDone: BoolDecision(value: false, p: 1), backend: "local", latencyMs: 0)
    }
}

extension Action {
    var isAppCommand: Bool {
        switch self {
        case .pim(.compose): false
        case .pim, .openApp, .closeApp, .openFolder: true
        default: false
        }
    }
}

public protocol FinderResolving: Sendable {
    func hasFolder(_ name: String) async -> Bool
}

extension StepCandidates {
    static func folderName(_ raw: String) -> String? {
        var words = tokens(SpokenCommand.shortcut(raw))[...]
        guard words.first == "open" || words.first == "show" || words.starts(with: ["go", "to"]) else { return nil }
        words = words.dropFirst(words.first == "go" ? 2 : 1)
        let inFinder = words.suffix(2) == ["in", "finder"]
        if inFinder { words = words.dropLast(2) }
        while let first = words.first, ["me", "my", "the"].contains(first) { words = words.dropFirst() }
        let explicitFolder = words.last == "folder"
        if explicitFolder { words = words.dropLast() }
        if words == ["music"], inFinder || explicitFolder { return "music folder" }
        return words.isEmpty ? nil : words.joined(separator: " ")
    }
}
