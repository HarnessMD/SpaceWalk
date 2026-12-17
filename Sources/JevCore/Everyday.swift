import Foundation

extension StepCandidates {
    public static func mayClose(_ bundle: String) -> Bool {
        let id = bundle.lowercased()
        return !id.isEmpty && id != "com.apple.finder" && id != "io.github.harnessmd.spacewalk"
            && !Config.denyApps.contains { $0.lowercased() == id }
            && !LockedListGate.shellApps.contains(id) && !LockedListGate.systemApps.contains(id)
    }

    enum CloseTarget {
        case app(Config.AppEntry)
        case unavailable(String)
    }

    /// nil leaves dialogs, sidebars, tabs and other controls to normal grounding.
    static func closeTarget(_ raw: String, apps: [Config.AppEntry], screen: Observation) -> CloseTarget? {
        var words = tokens(SpokenCommand.request(in: raw) ?? raw)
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
        let matches = (Config.apps + apps + [front, spaceWalk]).filter { app in
            ([app.name] + app.spoken.components(separatedBy: ", ")).contains {
                let name = tokens($0)
                return !name.isEmpty && (name == target || name == short)
            }
        }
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
