import Foundation
import JevCore
import JevMac
import Testing

@Suite struct FluidUseEosBackendTests {

    @Test func missingWeightsDirectoryThrowsUnavailableWithoutDownloading() async {
        let emptyDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("spacewalk-eos-missing-\(UUID().uuidString)", isDirectory: true)
        let backend = FluidUseDecision2Backend(model: .eos, modelsRootDirectory: emptyDir)

        #expect(backend.modelName == "eos-0.8b")
        #expect(backend.installedSnapshotDirectory() == nil)

        do {
            _ = try await backend.answer(
                state: .object(["trusted_user_words": .string("scroll down")]),
                questions: [Decision2BatchQuestion(id: "for_me", spec: .noul(instructions: "For me?"))]
            )
            Issue.record("Expected DeciderError.unavailable when weights are not installed")
        } catch let err as DeciderError {
            if case .unavailable = err {
                // Expected: fails cleanly without triggering any download.
            } else {
                Issue.record("Expected .unavailable, got \(err)")
            }
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    @Test func prepareEmitsNotInstalledAndThrowsWhenWeightsAbsent() async {
        let emptyDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("spacewalk-eos-prep-missing-\(UUID().uuidString)", isDirectory: true)
        let backend = FluidUseDecision2Backend(model: .eos, modelsRootDirectory: emptyDir)

        actor Box {
            var states: [LocalModelPreparationState] = []
            func append(_ s: LocalModelPreparationState) { states.append(s) }
        }
        let box = Box()

        do {
            try await backend.prepare { update in
                Task { await box.append(update.state) }
            }
            Issue.record("Expected DeciderError.unavailable")
        } catch let err as DeciderError {
            if case .unavailable = err {
                // Expected
            } else {
                Issue.record("Expected .unavailable, got \(err)")
            }
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(await backend.preparationState == .notInstalled)
    }

    @Test func toOrderedJSONProducesDeterministicCanonicalJSON() {
        let value: JSONValue = .object([
            "z": .number(2),
            "a": .string("hello"),
            "m": .array([.bool(true), .null]),
        ])
        let ordered = FluidUseDecision2Backend.toOrderedJSON(value)
        #expect(ordered.canonical == #"{"a":"hello","m":[true,null],"z":2.0}"#)
    }
}
