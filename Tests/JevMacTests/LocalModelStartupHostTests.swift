import AppKit
import Foundation
import JevCore
import SwiftUI
import Testing
@testable import JevMac

@MainActor
@Suite struct LocalModelStartupHostTests {
    @Test func installedLaunchRunsPrepareAndDeliversStatesOnMainActorWithoutOpeningMic() async {
        let backend = FakeLocalModelBackend(
            installed: true,
            plan: .emit([.compilingModel, .loading, .warmingUp, .ready])
        )
        var micOpens = 0
        var notices: [String] = []
        let host = LocalModelStartupHost(
            backend: backend,
            readSystemShortcuts: { [] },
            openMicrophone: { micOpens += 1 },
            onNotice: { notices.append($0) }
        )

        host.startAtLaunch()
        await host.activeTask?.value

        let installCalls = await backend.installCalls
        let prepareCalls = await backend.prepareCalls
        #expect(installCalls == 0)
        #expect(prepareCalls == 1)
        #expect(host.stateHistory == [.compilingModel, .loading, .warmingUp, .ready])
        #expect(host.state == .ready)
        #expect(host.state.allowsLocalPushToTalk == true)
        #expect(micOpens == 0, "launch itself must not open the microphone")
        #expect(notices.isEmpty)
    }

    @Test func uninstalledLaunchStaysNotInstalledUntilSetupInstallsAndPrepares() async {
        let backend = FakeLocalModelBackend(
            installed: false,
            plan: .emit([.compilingModel, .warmingUp, .ready])
        )
        var micOpens = 0
        var notices: [String] = []
        let host = LocalModelStartupHost(
            backend: backend,
            readSystemShortcuts: { [] },
            openMicrophone: { micOpens += 1 },
            onNotice: { notices.append($0) }
        )

        await host.launch()
        let initialInstallCalls = await backend.installCalls
        let initialPrepareCalls = await backend.prepareCalls
        #expect(host.state == .notInstalled)
        #expect(initialInstallCalls == 0, "must never download weights automatically at launch")
        #expect(initialPrepareCalls == 0)

        let blocked = await host.beginPushToTalkPress()
        #expect(blocked == .blocked(sentence: "Set up the local model before using push-to-talk."))
        #expect(micOpens == 0)
        #expect(notices == ["Set up the local model before using push-to-talk."])

        host.setup()
        await host.activeTask?.value

        let finalInstallCalls = await backend.installCalls
        let finalPrepareCalls = await backend.prepareCalls
        #expect(finalInstallCalls == 1)
        #expect(finalPrepareCalls == 1)
        #expect(host.state == .ready)
        #expect(host.stateHistory == [.compilingModel, .warmingUp, .ready])

        let allowed = await host.beginPushToTalkPress()
        #expect(allowed == .allowed)
        #expect(micOpens == 1)
        #expect(host.isMicrophoneOpen == true)
    }

    @Test func pushToTalkBlocksWhilePreparingAndOpensMicOnlyOnceReady() async {
        let gate = AsyncPauseGate()
        let backend = FakeLocalModelBackend(
            installed: true,
            plan: .custom { emit in
                emit(.compilingModel)
                emit(.loading)
                emit(.warmingUp)
                await gate.wait()
                emit(.ready)
            }
        )
        var micOpens = 0
        var notices: [String] = []
        let host = LocalModelStartupHost(
            backend: backend,
            readSystemShortcuts: { [] },
            openMicrophone: { micOpens += 1 },
            onNotice: { notices.append($0) }
        )

        host.startAtLaunch()
        // Wait deterministically until preparation reaches `gate.wait()` after emitting `.warmingUp`,
        // then let `@MainActor` drain the buffered stream updates.
        await gate.waitUntilArrived()
        for _ in 0..<10_000 where host.state != .warmingUp {
            await Task.yield()
        }
        #expect(host.state == .warmingUp)
        #expect(host.state.allowsLocalPushToTalk == false)

        let midWarmupPress = await host.beginPushToTalkPress()
        #expect(midWarmupPress == .blocked(sentence: "The local model is still preparing. Try push-to-talk again in a moment."))
        #expect(micOpens == 0, "microphone must not open while Eos is warming up")
        #expect(host.isMicrophoneOpen == false)
        #expect(notices.count == 1)

        await gate.resume()
        await host.activeTask?.value
        #expect(host.state == .ready)

        let firstReadyPress = await host.beginPushToTalkPress()
        let secondReadyPress = await host.beginPushToTalkPress()
        #expect(firstReadyPress == .allowed)
        #expect(secondReadyPress == .allowed)
        #expect(micOpens == 1, "microphone opens lazily once and stays open across holds")
    }

    @Test func retryRerunsPrepareAfterFailureAndPreservesErrorForStartupView() async {
        let backend = FakeLocalModelBackend(
            installed: true,
            plan: .failOnceThenEmit(POSIXError(.ENOSPC), then: [.loading, .warmingUp, .ready])
        )
        var micOpens = 0
        var notices: [String] = []
        let host = LocalModelStartupHost(
            backend: backend,
            readSystemShortcuts: { [] },
            openMicrophone: { micOpens += 1 },
            onNotice: { notices.append($0) }
        )

        await host.launch()
        #expect(host.state == .failed)
        #expect((host.lastError as? POSIXError)?.code == .ENOSPC)

        let blocked = await host.beginPushToTalkPress()
        #expect(blocked == .blocked(sentence: "The local model isn't ready. Try again, or choose a hosted model in Settings."))
        #expect(micOpens == 0)
        #expect(notices.count == 1)

        host.retry()
        await host.activeTask?.value

        let prepareCalls = await backend.prepareCalls
        #expect(prepareCalls == 2)
        #expect(host.state == .ready)
        #expect(host.lastError == nil)

        let allowed = await host.beginPushToTalkPress()
        #expect(allowed == .allowed)
        #expect(micOpens == 1)
    }

    @Test func selectedAndValidHostedDeciderDoesNotWaitForEos() async throws {
        let backend = FakeLocalModelBackend(installed: false, plan: .emit([]))
        let creds = InMemoryCredentialStore()
        let swappable = SwappableDecider(
            localDefault: StubDecider(name: "eos-0.8b", hosted: false),
            hostedFactories: [
                .jev: { _, _ in StubDecider(name: "jev", hosted: true) },
            ],
            keyValidators: [
                .jev: FixedKeyValidator(acceptedKey: "valid-jev-key"),
            ],
            credentials: creds
        )

        var micOpens = 0
        let host = LocalModelStartupHost(
            backend: backend,
            swappableDecider: swappable,
            credentials: creds,
            shortcutStore: InMemoryPushToTalkShortcutStore(),
            readSystemShortcuts: { [] },
            openMicrophone: { micOpens += 1 }
        )

        await host.launch()
        #expect(host.state == .notInstalled)
        #expect(host.hostedDeciderReady == false)
        #expect(host.canOpenPushToTalk == false)

        // Rejected hosted key keeps Eos selected -> still blocked until Eos is ready.
        let rejected = await swappable.switchToHosted(.jev, newKey: "wrong-key")
        #expect(rejected == false)
        let stillBlocked = await host.beginPushToTalkPress()
        if case .blocked = stillBlocked {
            // Expected
        } else {
            Issue.record("Expected blocked push-to-talk when hosted key was rejected")
        }
        #expect(micOpens == 0)

        // Valid hosted key activates Jev -> push-to-talk and UI proceed immediately without Eos.
        let switched = await swappable.switchToHosted(.jev, newKey: "valid-jev-key")
        #expect(switched == true)
        await host.refreshDeciderSelection()
        #expect(host.hostedDeciderReady == true)
        #expect(host.canOpenPushToTalk == true)
        #expect(host.state == .notInstalled, "Eos remains uninstalled while hosted Jev runs")

        let hostedPress = await host.beginPushToTalkPress()
        #expect(hostedPress == .allowed)
        #expect(micOpens == 1)

        // Switching back to local Eos restores the local readiness gate (while keeping the saved key).
        await swappable.useLocal()
        let backOnLocalPress = await host.beginPushToTalkPress()
        #expect(host.hostedDeciderReady == false)
        #expect(backOnLocalPress == .blocked(sentence: "Set up the local model before using push-to-talk."))
    }

    @Test func startupViewRendersDarrellViewAndNeverReplacesActiveTask() {
        let backend = FakeLocalModelBackend(installed: false, plan: .emit([]))
        let host = LocalModelStartupHost(backend: backend, readSystemShortcuts: { [] })

        let startupHosting = NSHostingView(
            rootView: LocalModelStartupView(host: host, isTaskActive: false) {
                Text("Panel Ready")
            }
        )
        startupHosting.frame = NSRect(x: 0, y: 0, width: 480, height: 140)
        startupHosting.layoutSubtreeIfNeeded()
        #expect(startupHosting.fittingSize.width >= 470)

        let activeTaskHosting = NSHostingView(
            rootView: LocalModelStartupView(host: host, isTaskActive: true) {
                Text("Stop")
            }
        )
        activeTaskHosting.frame = NSRect(x: 0, y: 0, width: 200, height: 60)
        activeTaskHosting.layoutSubtreeIfNeeded()
        #expect(activeTaskHosting.fittingSize.width < 470, "active task bypasses the 470-pt startup card so Stop stays visible")
    }

    @Test func panelHostViewBindsStartupAndRevealsPanelOnceReady() async {
        let backend = FakeLocalModelBackend(
            installed: true,
            plan: .emit([.warmingUp, .ready])
        )
        let startup = LocalModelStartupHost(backend: backend, readSystemShortcuts: { [] })
        let panelHost = PanelHostTests.host()

        let hosting = NSHostingView(rootView: PanelHostView(host: panelHost, startup: startup))
        hosting.frame = NSRect(x: 0, y: 0, width: 480, height: 260)
        hosting.layoutSubtreeIfNeeded()
        #expect(startup.state == .notInstalled)

        await startup.launch()
        hosting.layoutSubtreeIfNeeded()
        #expect(startup.state == .ready)
        #expect(startup.canOpenPushToTalk == true)
    }

    @Test func defaultShortcutAvoidsMacOSDefaultsAndTakenSpaceWalkKeys() throws {
        let def = PushToTalkShortcut.defaultShortcut
        #expect(def.spec == "ctrl+shift+space")
        #expect(def.display == "⌃⇧Space")
        #expect(def.spoken == "Control Shift Space")
        #expect(def.isReservedBySpaceWalk == false)

        let ctrlAltJ = try #require(PushToTalkShortcut.parse("ctrl+alt+j"))
        let ctrlOptSpace = try #require(PushToTalkShortcut.parse("ctrl+opt+space"))
        let killSwitch = try #require(PushToTalkShortcut.parse("ctrl+opt+cmd+."))
        #expect(ctrlAltJ.isReservedBySpaceWalk == true)
        #expect(ctrlOptSpace.isReservedBySpaceWalk == true)
        #expect(killSwitch.isReservedBySpaceWalk == true)
        #expect(!PushToTalkShortcut.presets.contains(ctrlAltJ))
        #expect(!PushToTalkShortcut.presets.contains(ctrlOptSpace))

        // Simulated macOS system defaults: 60 (⌃Space), 61 (⌃⌥Space), 64 (⌘Space), 65 (⌥⌘Space).
        let appleDefaultsPlist: [String: Any] = [
            "60": ["enabled": true, "value": ["type": "standard", "parameters": [32, 49, 262_144]]],
            "61": ["enabled": true, "value": ["type": "standard", "parameters": [32, 49, 786_432]]],
            "64": ["enabled": true, "value": ["type": "standard", "parameters": [32, 49, 1_048_576]]],
            "65": ["enabled": true, "value": ["type": "standard", "parameters": [32, 49, 1_572_864]]],
        ]
        let systemEntries = SystemShortcutClashDetector.parseSymbolicHotKeysDictionary(appleDefaultsPlist)
        #expect(SystemShortcutClashDetector.detectClash(for: def, enabledShortcuts: systemEntries) == nil)

        let ctrlSpace = try #require(PushToTalkShortcut.parse("ctrl+space"))
        let clash = try #require(SystemShortcutClashDetector.detectClash(for: ctrlSpace, enabledShortcuts: systemEntries))
        #expect(clash.featureName == "switching input sources")
        #expect(clash.sentence.contains("⌃Space"))
        #expect(clash.sentence.contains("switching input sources"))
        #expect(clash.alternatives.contains(def))
    }

    @Test func launchDetectsSystemShortcutClashAndSelectShortcutRebindsLive() async throws {
        let ctrlSpace = try #require(PushToTalkShortcut.parse("ctrl+space"))
        let store = InMemoryPushToTalkShortcutStore(initial: ctrlSpace)
        let backend = FakeLocalModelBackend(installed: true, plan: .emit([.ready]))

        let applePlist: [String: Any] = [
            "60": ["enabled": true, "value": ["type": "standard", "parameters": [32, 49, 262_144]]],
        ]
        let enabledSystem = SystemShortcutClashDetector.parseSymbolicHotKeysDictionary(applePlist)

        var reboundTo: [PushToTalkShortcut] = []
        var notices: [String] = []
        let host = LocalModelStartupHost(
            backend: backend,
            shortcutStore: store,
            readSystemShortcuts: { enabledSystem },
            onShortcutChanged: { newKey in
                reboundTo.append(newKey)
                return false
            },
            onNotice: { notices.append($0) }
        )

        await host.launch()
        let clash = try #require(host.shortcutClash)
        #expect(clash.shortcut == ctrlSpace)
        #expect(notices.contains(where: { $0.contains("switching input sources") }))
        #expect(!clash.alternatives.contains(ctrlSpace))

        let replacement = try #require(clash.alternatives.first)
        host.selectShortcut(replacement)

        #expect(host.shortcut == replacement)
        #expect(store.loadShortcut() == replacement)
        #expect(reboundTo == [replacement])
        #expect(host.shortcutClash == nil)
        #expect(host.lastNotice == nil)
    }

    @Test func alwaysListeningWithoutExperimentalOptInKeepsEffectiveCaptureModeNil() {
        let unapprovedAlwaysOn = EosDeciderConfig(
            captureMode: .alwaysListening,
            experimentalAlwaysListeningEnabled: false
        )
        #expect(unapprovedAlwaysOn.effectiveCaptureMode == nil)

        let pushToTalkDefault = EosDeciderConfig(
            captureMode: .pushToTalk,
            experimentalAlwaysListeningEnabled: false
        )
        #expect(pushToTalkDefault.effectiveCaptureMode == .pushToTalk)
    }
}

// MARK: - Test doubles (no Core ML, no network, no microphone)

private actor FakeLocalModelBackend: LocalModelPreparing {
    enum Plan: Sendable {
        case emit([LocalModelPreparationState])
        case failOnceThenEmit(any Error, then: [LocalModelPreparationState])
        case custom(@Sendable (@Sendable (LocalModelPreparationState) -> Void) async throws -> Void)
    }

    private var installed: Bool
    private let plan: Plan
    private(set) var installCalls = 0
    private(set) var prepareCalls = 0

    init(installed: Bool, plan: Plan) {
        self.installed = installed
        self.plan = plan
    }

    func isInstalled() async -> Bool {
        installed
    }

    func install() async throws {
        installCalls += 1
        installed = true
    }

    func prepare(onStateChange: (@Sendable (LocalModelPreparationUpdate) -> Void)?) async throws {
        prepareCalls += 1
        guard installed else {
            onStateChange?(LocalModelPreparationUpdate(state: .notInstalled, message: "Local model not installed"))
            throw DeciderError.unavailable("not installed")
        }

        switch plan {
        case .emit(let states):
            for s in states {
                onStateChange?(LocalModelPreparationUpdate(state: s, message: "state \(s.rawValue)"))
            }
        case .failOnceThenEmit(let error, let states):
            if prepareCalls == 1 {
                onStateChange?(LocalModelPreparationUpdate(state: .loading, message: "Preparing the local model"))
                onStateChange?(LocalModelPreparationUpdate(state: .failed, message: "Local model unavailable"))
                throw error
            }
            for s in states {
                onStateChange?(LocalModelPreparationUpdate(state: s, message: "state \(s.rawValue)"))
            }
        case .custom(let body):
            try await body { state in
                onStateChange?(LocalModelPreparationUpdate(state: state, message: "state \(state.rawValue)"))
            }
        }
    }
}

private actor AsyncPauseGate {
    private var arrived = false
    private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []
    private var resumed = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        arrived = true
        let pendingArrivals = arrivalWaiters
        arrivalWaiters.removeAll()
        for a in pendingArrivals { a.resume() }

        if resumed { return }
        await withCheckedContinuation { cont in
            waiters.append(cont)
        }
    }

    func waitUntilArrived() async {
        if arrived { return }
        await withCheckedContinuation { cont in
            arrivalWaiters.append(cont)
        }
    }

    func resume() {
        resumed = true
        let all = waiters
        waiters.removeAll()
        for w in all { w.resume() }
    }
}

private struct StubDecider: Decider {
    let name: String
    let capabilities: DeciderCapabilities

    init(name: String, hosted: Bool) {
        self.name = name
        self.capabilities = DeciderCapabilities(nativeMultiQuestion: true, acceptsImages: false, hosted: hosted)
    }

    func decide(_ batch: DecisionBatch) async throws -> StepDecisions {
        throw DeciderError.unavailable("stub")
    }
}

private struct FixedKeyValidator: HostedKeyValidating {
    let acceptedKey: String
    func validate(apiKey: String) async -> Bool {
        apiKey == acceptedKey
    }
}
