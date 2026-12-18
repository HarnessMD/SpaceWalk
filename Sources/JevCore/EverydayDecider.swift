import Foundation

/// Resolve explicit controls, music and document requests locally.
struct EverydayDecider: Decider {
    let inner: any Decider
    var name: String { inner.name }
    var capabilities: DeciderCapabilities { inner.capabilities }

    func decide(_ batch: DecisionBatch) async throws -> StepDecisions {
        if let answer = Self.localDecision(batch) { return answer }
        return try await inner.decide(batch)
    }

    /// No fallback to the wrapped decider, even when no shortcut matches.
    static func localDecision(_ batch: DecisionBatch) -> StepDecisions? {
        let action: StepAction
        if let playback = StepCandidates.music(batch.utterance.rawText, on: batch.observation) {
            let previous = batch.lastVerification?.expected
            let searching = previous?.hasPrefix("Spotify shows search results") == true
            if previous != nil && !searching && previous != "Spotify is frontmost" {
                action = .done
            } else if let next = playback.first {
                if case .openApp = next.action, previous != nil {
                    action = .wait
                } else if case .spotifySearch = next.action, searching {
                    action = .wait
                } else {
                    action = .candidate(id: next.id)
                }
            } else {
                action = .done
            }
        } else if let options = StepCandidates.choice(batch.utterance.rawText, on: batch.observation) {
            let opening = "The options are visible"
            if let previous = batch.lastVerification, previous.expected != opening {
                action = .done
            } else if let option = options.first {
                action = batch.lastResult != nil && option.expectedPostcondition == opening ? .wait : .candidate(id: option.id)
            } else {
                action = batch.lastResult == nil ? .done : .wait
            }
        } else if let files = StepCandidates.document(batch.utterance.rawText, on: batch.observation) {
            if let file = files.first, batch.lastResult == nil {
                action = .candidate(id: file.id)
            } else {
                action = .done
            }
        } else {
            return nil
        }
        return Self.local(action, batch)
    }

    static func local(_ action: StepAction, _ batch: DecisionBatch) -> StepDecisions {
        let done = action == .done
        let yes = BoolDecision(value: true, p: 1)
        return StepDecisions(snapshotId: batch.snapshotId, intentEpoch: batch.intentEpoch,
                             forMe: yes, requestComplete: yes,
                             action: action, actionP: 1,
                             risk: RiskDecision(level: .low, score: 0),
                             taskDone: BoolDecision(value: done, p: 1), backend: "local", latencyMs: 0)
    }
}

public struct DocumentOptions: Codable, Sendable, Equatable {
    public var folder: Bool
    public var spreadsheet: Bool
    public var reveal: Bool
}

extension StepCandidates {
    static func document(_ raw: String, on screen: Observation) -> [Candidate]? {
        var words = tokens(SpokenCommand.shortcut(raw))
        guard let verb = words.first, ["open", "find", "show"].contains(verb) else { return nil }
        words.removeFirst()
        let finder = words.suffix(2) == ["in", "finder"]
        if finder { words.removeLast(2) }
        while let word = words.first, ["me", "the", "my", "a"].contains(word) { words.removeFirst() }
        let kind: String
        if let first = words.first, SiteShortcuts.files.contains(first) {
            kind = words.removeFirst()
            if words.first == "called" || words.first == "named" { words.removeFirst() }
        } else if let last = words.last, SiteShortcuts.files.contains(last) {
            kind = words.removeLast()
        } else if finder { kind = "file" }
        else { return nil }
        guard !words.isEmpty else { return [] }
        var file = Candidate(id: "c01", snapshotId: screen.snapshotId,
                             action: .openFile(query: words.joined(separator: " "), imagesOnly: SiteShortcuts.images.contains(kind)),
                             expectedPostcondition: "A document opens or Finder shows matches")
        file.documentOptions = DocumentOptions(folder: kind == "folder", spreadsheet: kind == "spreadsheet", reveal: verb != "open")
        return [file]
    }
}
