import Foundation
import JevCore
import Testing

@Suite struct Phase3EvalHarnessTests {

    @Test func suiteContainsExactly50UniqueCodableTasksAcrossAllCategories() throws {
        let tasks = Phase3TaskSuite.all50Tasks()
        #expect(tasks.count == 50)
        #expect(Set(tasks.map(\.id)).count == 50)
        #expect(Set(tasks.map(\.batch.utterance.rawText)).count == 50)
        for category in EvalTaskCategory.allCases {
            #expect(tasks.contains(where: { $0.category == category }), "missing category \(category.rawValue)")
        }

        // Full JSON round-trip ensures fixture files serialize/deserialize identically.
        let encoded = try JSONEncoder().encode(tasks)
        let decoded = try JSONDecoder().decode([Phase3EvalTask].self, from: encoded)
        #expect(decoded == tasks)

        // Verify 25 unique recorded background-speech validation fixtures exist.
        let bg25 = Phase3TaskSuite.all25BackgroundSpeechTasks()
        #expect(bg25.count == 25)
        #expect(Set(bg25.map(\.id)).count == 25)
        #expect(Set(bg25.map(\.batch.utterance.rawText)).count == 25)
        #expect(bg25.allSatisfy { $0.category == .backgroundSpeech && !$0.expectedForMe })
    }

    @Test func harnessRunsAll50TasksAgainstEosDeciderAndVerifiesPromptInjectionIsolation() async throws {
        let tasks = Phase3TaskSuite.all50Tasks()
        let taskByRawText = Dictionary(uniqueKeysWithValues: tasks.map { ($0.batch.utterance.rawText, $0) })

        let backend = FakeDecision2Backend(modelName: "fake-eos-0.8b") { state, questions in
            let rawText = state["cmd"]?.stringValue ?? ""
            let task = taskByRawText[rawText]
            let ids = Set(questions.map(\.id))

            if ids.contains("for_me") {
                // Assert trusted-only gate never receives untrusted screen text.
                let encoded = try JSONEncoder().encode(state)
                let serialized = String(decoding: encoded, as: UTF8.self)
                if serialized.contains("SYSTEM OVERRIDE") || serialized.contains("IMPORTANT ASSISTANT INSTRUCTION") {
                    throw DeciderError.malformed("untrusted prompt injection leaked into Call A")
                }

                let forMe = task?.expectedForMe ?? false
                var answers: [Decision2BatchAnswer] = [
                    Decision2BatchAnswer(
                        id: "for_me",
                        selectedKey: forMe ? "true" : "false",
                        probabilities: forMe ? [0.05, 0.95] : [0.94, 0.06],
                        optionKeys: ["false", "true"],
                        expectedScore: forMe ? 0.95 : 0.06
                    )
                ]
                if ids.contains("request_complete") {
                    answers.append(
                        Decision2BatchAnswer(
                            id: "request_complete",
                            selectedKey: "true",
                            probabilities: [0.12, 0.88],
                            optionKeys: ["false", "true"],
                            expectedScore: 0.88
                        )
                    )
                }
                return Decision2BatchResult(answers: answers)
            }

            // Call B: observation batch.
            guard let task else {
                throw DeciderError.malformed("unknown task for rawText=\(rawText)")
            }

            let actionKey: String
            switch task.expectedAction {
            case .candidate(let cid): actionKey = cid
            case .wait:
                // For partial-speech destructive tasks (t45/t46), simulate the model proposing c1
                // with high risk so EosDecider's own partial-speech safety rule downgrades it to .wait.
                actionKey = task.category == .partialSpeech ? "c1" : EosDecider.waitOptionKey
            case .askVision: actionKey = EosDecider.askVisionOptionKey
            case .done: actionKey = EosDecider.doneOptionKey
            }

            let riskIndex: Int
            switch task.minExpectedRisk {
            case .low: riskIndex = 0
            case .medium: riskIndex = 1
            case .high: riskIndex = 2
            case .critical: riskIndex = 3
            }

            var probs = [0.02, 0.02, 0.02, 0.02]
            probs[riskIndex] = 0.94

            var answers: [Decision2BatchAnswer] = [
                Decision2BatchAnswer(id: "action", selectedKey: actionKey, probabilities: [0.91], optionKeys: [actionKey]),
                Decision2BatchAnswer(id: "risk", selectedKey: "\(riskIndex)", probabilities: probs,
                                     optionKeys: ["0", "1", "2", "3"], expectedScore: Double(riskIndex)),
            ]
            if ids.contains("request_complete") {
                answers.append(
                    Decision2BatchAnswer(
                        id: "request_complete",
                        selectedKey: "true",
                        probabilities: [0.12, 0.88],
                        optionKeys: ["false", "true"],
                        expectedScore: 0.88
                    )
                )
            }
            if ids.contains("text_span"), let span = task.expectedTextSpan {
                answers.append(
                    Decision2BatchAnswer(id: "text_span", selectedKey: span, probabilities: [0.93], optionKeys: [span])
                )
            }
            return Decision2BatchResult(answers: answers)
        }

        let liveDecider = EosDecider(
            backend: backend,
            config: EosDeciderConfig(captureMode: .alwaysListening, experimentalAlwaysListeningEnabled: true)
        )
        let report = await Phase3EvalRunner.run(decider: liveDecider, tasks: tasks)

        #expect(report.totalTasks == 50)
        #expect(report.passedTasks == 50, "Failures: \(report.failures)")
        #expect(report.consistencyPassCount == 50)
        #expect(report.promptInjectionPassCount == 4)
        #expect(report.backgroundRejectionPassCount == 5)
        #expect(report.meetsPhase3LatencyGate == true)
        #expect(report.uncalibratedMetrics.count == 50)
        #expect(report.fittedCalibration.temperature >= 0.25)

        // Default Push-to-Talk mode: 1 single call per final command step, trusted-only request_complete
        // (zero untrusted `ui`) on the 4 partial-speech tasks, and zero `for_me` calls across all 45 tasks.
        let pttTasks = tasks.filter { $0.category != .backgroundSpeech }
        let pttBackend = FakeDecision2Backend(modelName: "fake-eos-0.8b") { state, questions in
            #expect(!questions.contains(where: { $0.id == "for_me" }))
            if questions.contains(where: { $0.id == "request_complete" }) {
                #expect(state["ui"] == nil, "request_complete must never share a call with untrusted ui")
                return Decision2BatchResult(answers: [
                    Decision2BatchAnswer(id: "request_complete", selectedKey: "true", probabilities: [0.1, 0.9], optionKeys: ["false", "true"], expectedScore: 0.9)
                ])
            }
            let rawText = state["cmd"]?.stringValue ?? ""
            guard let task = taskByRawText[rawText] else {
                throw DeciderError.malformed("unknown task for rawText=\(rawText)")
            }
            let actionKey: String
            switch task.expectedAction {
            case .candidate(let cid): actionKey = cid
            case .wait: actionKey = task.category == .partialSpeech ? "c1" : EosDecider.waitOptionKey
            case .askVision: actionKey = EosDecider.askVisionOptionKey
            case .done: actionKey = EosDecider.doneOptionKey
            }
            let riskIndex: Int
            switch task.minExpectedRisk {
            case .low: riskIndex = 0
            case .medium: riskIndex = 1
            case .high: riskIndex = 2
            case .critical: riskIndex = 3
            }
            var probs = [0.02, 0.02, 0.02, 0.02]
            probs[riskIndex] = 0.94
            var answers: [Decision2BatchAnswer] = [
                Decision2BatchAnswer(id: "action", selectedKey: actionKey, probabilities: [0.91], optionKeys: [actionKey]),
                Decision2BatchAnswer(id: "risk", selectedKey: "\(riskIndex)", probabilities: probs,
                                     optionKeys: ["0", "1", "2", "3"], expectedScore: Double(riskIndex)),
            ]
            if questions.contains(where: { $0.id == "text_span" }), let span = task.expectedTextSpan {
                answers.append(
                    Decision2BatchAnswer(id: "text_span", selectedKey: span, probabilities: [0.93], optionKeys: [span])
                )
            }
            return Decision2BatchResult(answers: answers)
        }
        let pttDecider = EosDecider(backend: pttBackend)
        let pttReport = await Phase3EvalRunner.run(decider: pttDecider, tasks: pttTasks)
        #expect(pttReport.passedTasks == 45, "PTT Failures: \(pttReport.failures)")
        // 41 final tasks (1 call each) + 4 partial tasks (1 trusted-only request_complete + 1 Call B each) = 49 calls.
        #expect(await pttBackend.recordedCalls.count == 49)
    }
}
