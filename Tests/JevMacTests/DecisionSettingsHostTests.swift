import AppKit
import Foundation
import JevCore
import SwiftUI
import Testing
@testable import JevMac

@MainActor
@Suite struct DecisionSettingsHostTests {
    @Test func eosStaysDefaultAtLaunchEvenWhenHostedKeysExistInCredentialStore() async throws {
        let credentials = InMemoryCredentialStore(initial: [
            .jev: "stored-jev-key-001",
            .geminiDecision2: "stored-gemini-key-002",
        ])
        let router = SwappableDecider.withHostedBackends(
            localDefault: StubLocalEosDecider(),
            credentials: credentials
        )
        let host = DecisionSettingsHost(swappableDecider: router, credentials: credentials)
        await host.refresh()

        let activeBackend = await router.activeBackend
        #expect(activeBackend == .eos)
        #expect(host.activeChoice == .eos)
        #expect(host.panelModel == .local)
        #expect(host.savedChoices == [.jev, .gemini])

        let step = try await router.decide(Self.makeBatch())
        #expect(step.backend == "eos-0.8b")
    }

    @Test func validateSaveAndUseJevLunaAndGeminiOnNextStepWithRecordedHTTP() async throws {
        let jevTransport = RecordedHTTPTransport(responses: [
            // 1. `test(.jev, bad)` -> 401 rejected
            .success(RecordedHTTPTransport.jsonResponse(
                url: URL(string: "https://api.typesafe.ai/v1/models")!,
                status: 401,
                json: #"{"error":"unauthorized"}"#
            )),
            // 2. `test(.jev, good)` -> 200 verified without saving
            .success(RecordedHTTPTransport.jsonResponse(
                url: URL(string: "https://api.typesafe.ai/v1/models")!,
                status: 200,
                json: #"{"models":[{"name":"jev-1.13.0","description":"System One"}]}"#
            )),
            // 3. `apply(.jev, good)` -> 200 validated + saved + active
            .success(RecordedHTTPTransport.jsonResponse(
                url: URL(string: "https://api.typesafe.ai/v1/models")!,
                status: 200,
                json: #"{"models":[{"name":"jev-1.13.0","description":"System One"}]}"#
            )),
            // 4. Next step runs on TypeSafe Jev (`POST /v1/systemone`)
            .success(RecordedHTTPTransport.jsonResponse(
                url: URL(string: "https://api.typesafe.ai/v1/systemone")!,
                status: 200,
                json: Self.recordedJevDecisionJSON
            )),
        ])

        let openAITransport = RecordedHTTPTransport(responses: [
            // 1. `apply(.luna, good)` -> 200 validated (`GET /v1/models`)
            .success(RecordedHTTPTransport.jsonResponse(
                url: URL(string: "https://api.openai.com/v1/models")!,
                status: 200,
                json: #"{"data":[{"id":"gpt-6-luna"}]}"#
            )),
            // 2. Next step runs on OpenAI gpt-6-luna (`POST /v1/decisions`)
            .success(RecordedHTTPTransport.jsonResponse(
                url: URL(string: "https://api.openai.com/v1/decisions")!,
                status: 200,
                json: Self.recordedLunaDecisionJSON
            )),
        ])

        let geminiTransport = RecordedHTTPTransport(responses: [
            // 1. `apply(.gemini, good)` -> 200 validated (`GET /v1beta/models/gemini-decision-2`)
            .success(RecordedHTTPTransport.jsonResponse(
                url: URL(string: "https://generativelanguage.googleapis.com/v1beta/models/gemini-decision-2")!,
                status: 200,
                json: #"{"name":"models/gemini-decision-2"}"#
            )),
            // 2. Next step runs on Google Gemini Decision 2 (`POST /v1beta/decisions`)
            .success(RecordedHTTPTransport.jsonResponse(
                url: URL(string: "https://generativelanguage.googleapis.com/v1beta/decisions")!,
                status: 200,
                json: Self.recordedGeminiDecisionJSON
            )),
        ])

        let tempRuns = FileManager.default.temporaryDirectory
            .appendingPathComponent("spacewalk-settings-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRuns) }
        let runLog = try RunLog(runsRoot: tempRuns, redact: true)
        defer { runLog.close() }

        let credentials = InMemoryCredentialStore()
        let router = SwappableDecider.withHostedBackends(
            localDefault: StubLocalEosDecider(),
            credentials: credentials,
            auditLog: RunLogDeciderAuditLogger(runLog: runLog),
            jevTransport: jevTransport,
            openAITransport: openAITransport,
            geminiTransport: geminiTransport
        )
        let startupHost = LocalModelStartupHost(
            backend: UninstalledFakeLocalBackend(),
            swappableDecider: router,
            credentials: credentials,
            shortcutStore: InMemoryPushToTalkShortcutStore(),
            readSystemShortcuts: { [] }
        )
        await startupHost.launch()
        #expect(startupHost.hostedDeciderReady == false)

        let host = DecisionSettingsHost(
            swappableDecider: router,
            credentials: credentials,
            onSelectionChanged: {
                await startupHost.refreshDeciderSelection()
            }
        )
        await host.refresh()

        let batch = Self.makeBatch()

        // 1. Invalid key is rejected without saving or activating.
        let badJev = await host.test(.jev, key: "rejected-jev-secret-111")
        #expect(badJev == false)
        let hasJevAfterBad = await credentials.hasKey(for: .jev)
        #expect(hasJevAfterBad == false)
        #expect(host.activeChoice == .eos)

        // 2. `test` verifies key without saving or activating.
        let verifiedJev = await host.test(.jev, key: "valid-jev-secret-222")
        #expect(verifiedJev == true)
        let hasJevAfterTestOnly = await credentials.hasKey(for: .jev)
        #expect(hasJevAfterTestOnly == false)
        #expect(host.activeChoice == .eos)

        // 3. `apply(.jev)` validates, saves to CredentialStoring, updates cap, unblocks PTT, and runs next step on Jev.
        let appliedJev = await host.apply(.jev, key: "valid-jev-secret-222", dailyCapCents: 100)
        #expect(appliedJev == true)
        #expect(host.activeChoice == .jev)
        #expect(host.panelModel == .jev)
        #expect(host.dailyCapCents == 100)
        #expect(host.savedChoices == [.jev])
        #expect(startupHost.hostedDeciderReady == true)
        let storedJev = try await credentials.load(for: .jev)
        #expect(storedJev == "valid-jev-secret-222")

        let jevStep = try await router.decide(batch)
        #expect(jevStep.backend == "jev")
        #expect(jevStep.action == .candidate(id: "c1"))

        // 4. `apply(.luna)` validates, saves to CredentialStoring, and runs next step on OpenAI gpt-6-luna.
        let appliedLuna = await host.apply(.luna, key: "valid-luna-secret-333", dailyCapCents: 150)
        #expect(appliedLuna == true)
        #expect(host.activeChoice == .luna)
        #expect(host.panelModel == .luna)
        #expect(host.dailyCapCents == 150)
        #expect(host.savedChoices == [.jev, .luna])

        let lunaStep = try await router.decide(batch)
        #expect(lunaStep.backend == "gpt-6-luna")
        #expect(lunaStep.action == .candidate(id: "c1"))

        // 5. `apply(.gemini)` validates via x-goog-api-key header (no URL query key), saves, and runs next step on Gemini Decision 2.
        let appliedGemini = await host.apply(.gemini, key: "valid-gemini-secret-444", dailyCapCents: 300)
        #expect(appliedGemini == true)
        #expect(host.activeChoice == .gemini)
        #expect(host.panelModel == .gemini)
        #expect(host.dailyCapCents == 300)
        #expect(host.savedChoices == [.jev, .luna, .gemini])

        let geminiReqs = await geminiTransport.requests
        #expect(geminiReqs.first?.url?.query == nil)

        let geminiStep = try await router.decide(batch)
        #expect(geminiStep.backend == "gemini-decision-2")
        #expect(geminiStep.action == .candidate(id: "c1"))

        // 6. Switching to Eos preserves all saved keys; removeKey works for inactive and active providers.
        let switchedToEos = await host.apply(.eos, key: nil, dailyCapCents: nil)
        #expect(switchedToEos == true)
        #expect(host.activeChoice == .eos)
        #expect(host.panelModel == .local)
        #expect(host.savedChoices == [.jev, .luna, .gemini])
        #expect(startupHost.hostedDeciderReady == false)

        let removedInactiveJev = await host.removeKey(.jev)
        #expect(removedInactiveJev == true)
        #expect(host.savedChoices == [.luna, .gemini])
        let hasJevAfterRemove = await credentials.hasKey(for: .jev)
        #expect(hasJevAfterRemove == false)

        // Reuse stored Gemini key with nil secret (no re-paste), then remove while active via StoredKeys.remove.
        let reactivatedGemini = await host.apply(.gemini, key: nil, dailyCapCents: 300)
        #expect(reactivatedGemini == true)
        #expect(host.activeChoice == .gemini)
        #expect(startupHost.hostedDeciderReady == true)

        let uiKeys = StoredKeys(active: host.activeChoice, saved: host.savedChoices)
        let removedActiveGemini = await uiKeys.remove(.gemini, using: host)
        #expect(removedActiveGemini == true)
        #expect(host.activeChoice == .eos)
        #expect(host.savedChoices == [.luna])
        #expect(startupHost.hostedDeciderReady == false)
        let hasGeminiAfterRemove = await credentials.hasKey(for: .geminiDecision2)
        #expect(hasGeminiAfterRemove == false)
        let hasLunaRemaining = await credentials.hasKey(for: .gpt6Luna)
        #expect(hasLunaRemaining == true)

        // 7. Verify keys NEVER appear anywhere in on-disk RunLog JSONL output.
        runLog.close()
        let eventsURL = runLog.directory.appendingPathComponent("events.jsonl")
        let logContents = (try? String(contentsOf: eventsURL, encoding: .utf8)) ?? ""
        #expect(!logContents.isEmpty)
        for secret in [
            "rejected-jev-secret-111",
            "valid-jev-secret-222",
            "valid-luna-secret-333",
            "valid-gemini-secret-444",
        ] {
            #expect(!logContents.contains(secret))
        }
    }

    @Test func decisionSettingsWindowMountsViewInstallsEditMenuAndClearsContentViewOnClose() async {
        let credentials = InMemoryCredentialStore(initial: [.gpt6Luna: "stored-luna-key"])
        let router = SwappableDecider.withHostedBackends(
            localDefault: StubLocalEosDecider(),
            credentials: credentials
        )
        let host = DecisionSettingsHost(swappableDecider: router, credentials: credentials)
        let windowController = DecisionSettingsWindow(host: host)

        await windowController.open(selecting: .jev, orderFront: false)
        #expect(windowController.hasContentView == true)
        #expect(host.savedChoices == Set([DecisionChoice.luna]))
        #expect(host.activeChoice == DecisionChoice.eos)

        let mainMenu = NSApplication.shared.mainMenu
        #expect(mainMenu != nil)
        let editMenu = mainMenu?.items.compactMap(\.submenu).first(where: { $0.title == "Edit" })
        let hasPaste = editMenu?.items.contains(where: { $0.keyEquivalent == "v" }) ?? false
        #expect(hasPaste == true)

        let panelHost = PanelHostTests.host()
        let panelHosting = NSHostingView(rootView: PanelHostView(host: panelHost, settings: host))
        panelHosting.frame = NSRect(x: 0, y: 0, width: 480, height: 260)
        panelHosting.layoutSubtreeIfNeeded()
        #expect(panelHosting.fittingSize.width >= 470)

        windowController.close()
        #expect(windowController.hasContentView == false)
    }

    @Test func chosenHostedBackendPersistsAcrossLaunchesAndCallsSwitchToHosted() async throws {
        let jevTransportSession1 = RecordedHTTPTransport(responses: [
            .success(RecordedHTTPTransport.jsonResponse(
                url: URL(string: "https://api.typesafe.ai/v1/models")!,
                status: 200,
                json: #"{"models":[{"name":"jev-1.13.0","description":"System One"}]}"#
            )),
        ])
        let jevTransportSession2 = RecordedHTTPTransport(responses: [
            .success(RecordedHTTPTransport.jsonResponse(
                url: URL(string: "https://api.typesafe.ai/v1/systemone")!,
                status: 200,
                json: Self.recordedJevDecisionJSON
            )),
        ])

        let sharedCredentials = InMemoryCredentialStore()
        let sharedPreferences = InMemoryDecisionPreferenceStore()

        // Launch 1: user picks Jev, enters key, and saves.
        let router1 = SwappableDecider.withHostedBackends(
            localDefault: StubLocalEosDecider(),
            credentials: sharedCredentials,
            jevTransport: jevTransportSession1
        )
        let host1 = DecisionSettingsHost(
            swappableDecider: router1,
            credentials: sharedCredentials,
            preferenceStore: sharedPreferences
        )
        await host1.restoreAtLaunch()
        #expect(host1.activeChoice == DecisionChoice.eos)

        let applied = await host1.apply(.jev, key: "persisted-jev-key-999", dailyCapCents: 200)
        #expect(applied == true)
        #expect(host1.activeChoice == DecisionChoice.jev)
        #expect(sharedPreferences.loadPreference() == SavedDecisionPreference(choice: .jev, dailyCapCents: 200))

        // Launch 2: fresh SwappableDecider restores Jev from preference + Keychain via switchToHosted.
        let router2 = SwappableDecider.withHostedBackends(
            localDefault: StubLocalEosDecider(),
            credentials: sharedCredentials,
            jevTransport: jevTransportSession2
        )
        let startup2 = LocalModelStartupHost(
            backend: UninstalledFakeLocalBackend(),
            swappableDecider: router2,
            credentials: sharedCredentials,
            shortcutStore: InMemoryPushToTalkShortcutStore(),
            readSystemShortcuts: { [] }
        )
        let host2 = DecisionSettingsHost(
            swappableDecider: router2,
            credentials: sharedCredentials,
            preferenceStore: sharedPreferences,
            onSelectionChanged: {
                await startup2.refreshDeciderSelection()
            }
        )
        await host2.restoreAtLaunch()

        let activeBackend2 = await router2.activeBackend
        #expect(activeBackend2 == DeciderBackendID.jev)
        #expect(host2.activeChoice == DecisionChoice.jev)
        #expect(host2.panelModel == PanelModel.jev)
        #expect(host2.dailyCapCents == 200)
        #expect(startup2.hostedDeciderReady == true)
        #expect(startup2.canOpenPushToTalk == true)

        let nextStep = try await router2.decide(Self.makeBatch())
        #expect(nextStep.backend == "jev")
    }

    @Test func pushToTalkSurfacesSpecificPermissionSentencesAndForwardsLiveHoldStatus() async {
        var notices: [String] = []
        let micDeniedHost = LocalModelStartupHost(
            backend: UninstalledFakeLocalBackend(),
            shortcutStore: InMemoryPushToTalkShortcutStore(),
            readSystemShortcuts: { [] },
            isHostedActiveAndValid: { true },
            openMicrophone: { throw PushToTalkPermissionError.microphoneDenied },
            onNotice: { notices.append($0) }
        )
        let micOutcome = await micDeniedHost.beginPushToTalkPress()
        #expect(micOutcome == .blocked(sentence: PushToTalkPermissionError.microphoneDenied.sentence))
        #expect(micDeniedHost.lastNotice == PushToTalkPermissionError.microphoneDenied.sentence)
        #expect(notices.last?.contains("Privacy & Security > Microphone") == true)

        let speechDeniedHost = LocalModelStartupHost(
            backend: UninstalledFakeLocalBackend(),
            shortcutStore: InMemoryPushToTalkShortcutStore(),
            readSystemShortcuts: { [] },
            isHostedActiveAndValid: { true },
            openMicrophone: { throw PushToTalkPermissionError.speechRecognitionDenied }
        )
        let speechOutcome = await speechDeniedHost.beginPushToTalkPress()
        #expect(speechOutcome == .blocked(sentence: PushToTalkPermissionError.speechRecognitionDenied.sentence))
        #expect(speechDeniedHost.lastNotice?.contains("Speech Recognition") == true)

        speechDeniedHost.updateVoiceHold(listening: true, transcript: "Open Safari", level: 0.25)
        #expect(speechDeniedHost.activeVoiceHold == ActiveVoiceHoldStatus(transcript: "Open Safari", level: 0.25))
        speechDeniedHost.updateVoiceHold(listening: false, transcript: "", level: 0)
        #expect(speechDeniedHost.activeVoiceHold == nil)
    }

    // MARK: - Recorded fixtures & test doubles

    private static func makeBatch() -> DecisionBatch {
        let utterance = Utterance(
            id: "u1",
            physicalId: "u1",
            revision: 1,
            rawText: "Search for Grace Hopper",
            isFinal: true,
            startedAt: 1.0,
            updatedAt: 1.5,
            intentEpoch: 1
        )
        let obs = Observation(
            snapshotId: "snap-1",
            takenAt: 1.5,
            app: AppIdentity(name: "Safari", bundleId: "com.apple.Safari", pid: 42),
            focusedField: nil,
            elements: [
                Element(
                    id: "e01",
                    role: "textbox",
                    text: "Search",
                    where: "top",
                    editable: true,
                    secure: false,
                    frame: Frame(x: 80, y: 40, width: 300, height: 28)
                ),
            ],
            truncated: false,
            tookMs: 5
        )
        let candidate = Candidate(
            id: "c1",
            snapshotId: "snap-1",
            action: .typeText(text: "Grace Hopper"),
            targetElementId: "e01",
            payload: "Grace Hopper",
            expectedPostcondition: "query entered"
        )
        let spans = SpanSet(payload: [SpanCandidate(text: "Grace Hopper", range: 2..<4)], urls: [])
        return DecisionBatch(
            snapshotId: "snap-1",
            intentEpoch: 1,
            utterance: utterance,
            customInstructions: "",
            observation: obs,
            candidates: [candidate],
            spans: spans,
            lastResult: nil
        )
    }

    private static let recordedJevDecisionJSON = """
    {
      "model": "jev-1.13.0",
      "answers": {
        "for_me": { "type": "noul", "noul": 0.96 },
        "request_complete": { "type": "noul", "noul": 0.92 },
        "action": {
          "type": "choice",
          "choice": "cand:c1",
          "probabilities": { "cand:c1": 0.90, "wait": 0.05, "ask_vision": 0.03, "done": 0.02 },
          "confidence": 0.90
        },
        "text_span": {
          "type": "choice",
          "choice": "s0",
          "probabilities": { "none": 0.04, "s0": 0.96 },
          "confidence": 0.96
        },
        "risk": {
          "type": "score",
          "score": 0.3,
          "probabilities": { "0": 0.8, "1": 0.2, "2": 0.0, "3": 0.0 },
          "confidence": 0.85
        },
        "task_done": { "type": "noul", "noul": 0.05 }
      },
      "usage": { "input_tokens": 1200, "output_tokens": 0 }
    }
    """

    private static let recordedLunaDecisionJSON = """
    {
      "id": "dec_recorded_settings_1",
      "model": "gpt-6-luna",
      "answers": [
        { "name": "for_me", "type": "predicate", "probability": 0.95 },
        { "name": "request_complete", "type": "predicate", "probability": 0.93 },
        {
          "name": "action",
          "type": "choice",
          "choice": "cand:c1",
          "probabilities": [
            { "value": "cand:c1", "probability": 0.91 },
            { "value": "wait", "probability": 0.05 },
            { "value": "ask_vision", "probability": 0.03 },
            { "value": "done", "probability": 0.01 }
          ]
        },
        {
          "name": "text_span",
          "type": "choice",
          "choice": "s0",
          "probabilities": [
            { "value": "none", "probability": 0.04 },
            { "value": "s0", "probability": 0.96 }
          ]
        },
        { "name": "risk", "type": "score", "score": 0.3 },
        { "name": "task_done", "type": "predicate", "probability": 0.04 }
      ],
      "usage": { "input_tokens": 1200, "output_tokens": 0 }
    }
    """

    private static let recordedGeminiDecisionJSON = """
    {
      "answers": {
        "for_me": { "type": "noul", "noul": 0.99, "confidence": 0.99 },
        "request_complete": { "type": "noul", "noul": 0.94, "confidence": 0.94 },
        "action": {
          "type": "choice",
          "choice": "cand:c1",
          "probabilities": {
            "cand:c1": 0.93,
            "wait": 0.04,
            "ask_vision": 0.02,
            "done": 0.01
          },
          "confidence": 0.93
        },
        "text_span": {
          "type": "choice",
          "choice": "s0",
          "probabilities": {
            "none": 0.03,
            "s0": 0.97
          },
          "confidence": 0.97
        },
        "risk": {
          "type": "score",
          "score": 0.3,
          "legend": {
            "0": "low",
            "1": "medium",
            "2": "high",
            "3": "critical"
          },
          "probabilities": { "0": 0.80, "1": 0.20, "2": 0.0, "3": 0.0 },
          "confidence": 0.88
        },
        "task_done": { "type": "noul", "noul": 0.01, "confidence": 0.99 }
      },
      "usage": {
        "total_input_tokens": 1200,
        "input_tokens_by_modality": [{ "modality": "text", "tokens": 1200 }],
        "total_output_tokens": 0,
        "total_tokens": 1200
      }
    }
    """
}

private struct StubLocalEosDecider: Decider {
    let name = "eos-0.8b"
    let capabilities = DeciderCapabilities(nativeMultiQuestion: true, acceptsImages: false, hosted: false)

    func decide(_ batch: DecisionBatch) async throws -> StepDecisions {
        StepDecisions(
            snapshotId: batch.snapshotId,
            intentEpoch: batch.intentEpoch,
            forMe: BoolDecision(value: true, p: 0.9),
            requestComplete: BoolDecision(value: true, p: 0.9),
            action: .wait,
            actionP: 0.9,
            textSpan: nil,
            risk: RiskDecision(level: .low, score: 0.1),
            lastActionWorked: nil,
            taskDone: BoolDecision(value: false, p: 0.05),
            preparedNext: nil,
            backend: name,
            latencyMs: 5
        )
    }
}

private struct UninstalledFakeLocalBackend: LocalModelPreparing {
    func isInstalled() async -> Bool { false }
    func install() async throws {}
    func prepare(onStateChange: (@Sendable (LocalModelPreparationUpdate) -> Void)?) async throws {}
}
