import Foundation
import Testing
@testable import JevCore

/// The `Decider` seam: a fake backend, a JSON round trip, and the consistency check that stops
/// any backend from answering with ids or text the batch did not offer.
@Suite struct DeciderContractTests {
    struct FakeDecider: Decider {
        let name = "fake"
        let capabilities = DeciderCapabilities(nativeMultiQuestion: true, acceptsImages: false, hosted: false)
        let answer: @Sendable (DecisionBatch) -> StepDecisions
        func decide(_ batch: DecisionBatch) async throws -> StepDecisions { answer(batch) }
    }

    func batch(speculative: Bool = false) -> DecisionBatch {
        let frame = Frame(x: 10, y: 10, width: 80, height: 20)
        let archive = Element(id: "e01", role: "button", text: "Archive", where: "top-left", editable: false, secure: false, frame: frame)
        let obs = Observation(snapshotId: "s1", takenAt: 0, app: AppIdentity(name: "Mail", bundleId: "com.apple.mail", pid: 1),
                              focusedField: nil, elements: [archive], truncated: false, tookMs: 1)
        let utt = Utterance(id: "u1", physicalId: "u1", revision: 0, rawText: "archive it and type hello there",
                            isFinal: true, startedAt: 0, updatedAt: 0)
        let click = Candidate(id: "c1", snapshotId: "s1", action: .clickElement(elementId: "e01"), targetElementId: "e01",
                              expectedPostcondition: "message archived")
        let spans = SpanSet(payload: [SpanCandidate(text: "hello there", range: 4..<6)], urls: [])
        return DecisionBatch(snapshotId: "s1", intentEpoch: 0, utterance: utt, customInstructions: "", observation: obs,
                             candidates: [click], spans: spans, includeSpeculativeNext: speculative)
    }

    func answer(_ action: StepAction, span: String? = nil, snapshot: String = "s1", epoch: Int = 0) -> StepDecisions {
        StepDecisions(snapshotId: snapshot, intentEpoch: epoch, forMe: BoolDecision(value: true, p: 0.97),
                      requestComplete: BoolDecision(value: true, p: 0.9), action: action, actionP: 0.9, textSpan: span,
                      risk: RiskDecision(level: .medium, score: 0.4), taskDone: BoolDecision(value: false, p: 0.8),
                      backend: "fake", latencyMs: 12)
    }

    @Test func fakeBackendAnswersThroughTheProtocol() async throws {
        let d: any Decider = FakeDecider { _ in answer(.candidate(id: "c1")) }
        let b = batch()
        let out = try await d.decide(b)
        #expect(out.isConsistent(with: b))
        #expect(!d.capabilities.hosted)
    }

    @Test func roundTripsThroughJSON() throws {
        let b = batch()
        let a = answer(.candidate(id: "c1"), span: "hello there")
        #expect(try JSONDecoder().decode(DecisionBatch.self, from: JSONEncoder().encode(b)) == b)
        #expect(try JSONDecoder().decode(StepDecisions.self, from: JSONEncoder().encode(a)) == a)
    }

    @Test func rejectsWhatTheBatchDidNotOffer() {
        let b = batch()
        #expect(!answer(.candidate(id: "c9")).isConsistent(with: b))          // invented action
        #expect(!answer(.wait, span: "delete everything").isConsistent(with: b)) // free text
        #expect(!answer(.wait, snapshot: "s0").isConsistent(with: b))          // stale snapshot
        #expect(!answer(.wait, epoch: 1).isConsistent(with: b))                // other intent
        #expect(answer(.askVision).isConsistent(with: b))
    }

    @Test func preparedStepOnlyWhenAsked() {
        var a = answer(.candidate(id: "c1"))
        a.preparedNext = PreparedStep(basedOnSnapshotId: "s1", intentEpoch: 0, expectedBundleId: "com.apple.mail",
                                      expectedTarget: nil, candidate: batch().candidates[0], risk: .low, preparedAt: 0)
        #expect(!a.isConsistent(with: batch(speculative: false)))
        #expect(a.isConsistent(with: batch(speculative: true)))
    }

    @Test func riskLevelsAreOrdered() {
        #expect(RiskLevel.low < .medium && RiskLevel.medium < .high && RiskLevel.high < .critical)
    }
}
