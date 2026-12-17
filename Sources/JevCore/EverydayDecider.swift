import Foundation

/// Resolve explicit controls, music and document requests locally.
struct EverydayDecider: Decider {
    let inner: any Decider
    var name: String { inner.name }
    var capabilities: DeciderCapabilities { inner.capabilities }

    func decide(_ batch: DecisionBatch) async throws -> StepDecisions {
        let action: StepAction
        if let playback = StepCandidates.music(batch.utterance.rawText, on: batch.observation) {
            if let previous = batch.lastVerification, !previous.expected.hasPrefix("Spotify shows search results") {
                action = .done
            } else if let next = playback.first {
                if case .spotifySearch = next.action, batch.lastResult != nil {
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
            return try await inner.decide(batch)
        }
        let done = action == .done
        let yes = BoolDecision(value: true, p: 1)
        return StepDecisions(snapshotId: batch.snapshotId, intentEpoch: batch.intentEpoch,
                             forMe: yes, requestComplete: yes,
                             action: action, actionP: 1,
                             risk: RiskDecision(level: .low, score: 0),
                             taskDone: BoolDecision(value: done, p: 1), backend: "local", latencyMs: 0)
    }
}

extension StepCandidates {
    static func document(_ raw: String, on screen: Observation) -> [Candidate]? {
        let words = tokens(SpokenCommand.request(in: raw) ?? raw)
        guard words.first == "open", let kind = words.last,
              ["file", "document", "photo", "image", "picture"].contains(kind) else { return nil }
        let term = words.dropFirst().dropLast().drop(while: { ["my", "the"].contains($0) }).joined(separator: " ")
        guard !term.isEmpty else { return [] }
        let images = ["photo", "image", "picture"].contains(kind)
        return [Candidate(id: "c01", snapshotId: screen.snapshotId,
                          action: .openFile(query: term, imagesOnly: images),
                          expectedPostcondition: "A document opens or Finder shows matches")]
    }
}
