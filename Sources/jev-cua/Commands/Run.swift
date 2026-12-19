import AppKit
import AVFoundation
import Carbon.HIToolbox
import Combine
import CrashSignal
import Foundation
import JevCore
import JevMac
import Observation
import os
import SwiftUI

/// `jev-cua run [--provider dictation|sfspeech] [--ui notch|pill] [--hotkey ctrl+alt+j] [--dry-run] [--speak|--no-speak] [--no-overlay] [--redact] [--no-cache] [--quiet]`
/// Live voice control (plan Phase 3): recognizer -> VoiceLoop -> CommandSession -> executor, with
/// the notch overlay (or the pill), a status-bar item, spoken feedback, and three stop paths
/// (kill phrase, ⌃⌥Space, mouse to the top-left corner).
enum Run {
    #if AUDIO_FEED
    static let testAudio = CommandLine.arguments.contains { $0 == "--audio-feed" || $0.hasPrefix("--audio-feed=") }
    #endif
    /// EOF (including Force Quit) is terminal. Only a crash signal requests a restart.
    @MainActor private static var monitor: Process?
    @MainActor private static var quitPipe: Pipe?
    @MainActor private static func monitorExit(log: RunLog) {
        #if AUDIO_FEED
        guard !Run.testAudio else { return }
        #endif
        guard monitor == nil else { return }
        let helper = Process(), pipe = Pipe()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = ["-c", """
            IFS= read -r reason && [ "$reason" = crash ] || exit 0
            now=$(/bin/date +%s) || exit 1
            if [ -d "$2" ]; then
                last=$(/usr/bin/stat -f %m "$2") || exit 1
                [ "$((now - last))" -ge 600 ] || exit 0
                /bin/rmdir "$2" || exit 1
            fi
            /bin/mkdir -m 700 "$2" || exit 1
            /bin/sleep 5
            /usr/bin/open "$1"
            """, "SpaceWalk", Bundle.main.bundlePath,
            URL.applicationSupportDirectory.appending(path: "SpaceWalk.last-restart").path]
        helper.standardInput = pipe
        helper.environment = [:]
        do { try helper.run() }
        catch { log.log("restart_monitor_failed", [:]); return }
        monitor = helper
        quitPipe = pipe
        monitorCrashes(pipe.fileHandleForWriting.fileDescriptor)
        _ = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                                object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { stopMonitor() }
        }
    }

    @MainActor private static func stopMonitor() {
        guard let pipe = quitPipe else { return }
        monitorCrashes(-1)
        quitPipe = nil
        try? pipe.fileHandleForWriting.close()
    }

    @MainActor static var handsFree: HandsFree?
    @MainActor static var permissions: (gate: PermissionGate, onboarding: OnboardingWindow)?

    /// Everything that must outlive `setup`: since `main` is synchronous, `setup` returns and its
    /// locals would be freed while Carbon and AXObserver callbacks still point at them (a
    /// SIGSEGV in the hot key handler on 2026-09-20).
    @MainActor
    final class Live {
        let log: RunLog
        let decider: any JevDeciding
        let swappableDecider: SwappableDecider
        let startupHost: LocalModelStartupHost
        let startupWindow: StartupOverlayWindow?
        let settingsHost: DecisionSettingsHost
        let settingsWindow: DecisionSettingsWindow
        let perception: MacPerception
        let executor: MacExecutor
        let audio: AudioInput
        let speaker: Speaker
        let ui: RunUI
        let session: CommandSession
        let loop: VoiceLoop
        let stopper: Stopper
        let watcher: PerceptionWatcher
        let typed: TypedPanelUI?
        init(log: RunLog, decider: any JevDeciding, swappableDecider: SwappableDecider, startupHost: LocalModelStartupHost,
             startupWindow: StartupOverlayWindow?, settingsHost: DecisionSettingsHost, settingsWindow: DecisionSettingsWindow,
             perception: MacPerception, executor: MacExecutor, audio: AudioInput,
             speaker: Speaker, ui: RunUI, session: CommandSession, loop: VoiceLoop, stopper: Stopper,
             watcher: PerceptionWatcher, typed: TypedPanelUI?) {
            self.log = log; self.decider = decider; self.swappableDecider = swappableDecider; self.startupHost = startupHost
            self.startupWindow = startupWindow; self.settingsHost = settingsHost; self.settingsWindow = settingsWindow
            self.perception = perception; self.executor = executor; self.audio = audio
            self.speaker = speaker; self.ui = ui; self.session = session; self.loop = loop; self.stopper = stopper; self.watcher = watcher
            self.typed = typed
        }
    }
    @MainActor static var live: Live?
    /// Live mode's feed and decision loop, kept for the app's life.
    @MainActor static var liveMode: (feed: LiveFeed, loop: LiveDecisionLoop, follow: AnyCancellable?)?

    /// The decision loop, once the panel exists. Final words go through it when it does.
    private final class LiveLoopRef: Sendable {
        private let value = OSAllocatedUnfairLock<LiveDecisionLoop?>(initialState: nil)
        var loop: LiveDecisionLoop? {
            get { value.withLock { $0 } }
            set { value.withLock { $0 = newValue } }
        }
    }

    private struct UnconfiguredJevDecider: JevDeciding {
        func systemOne(state: JSONValue, questions: [String: Question], model: String?) async throws -> JevResponse {
            throw JevError.missingAPIKey("JEV_API_KEY")
        }
    }

    @MainActor
    private final class TypedPanelRef {
        weak var value: TypedPanelUI?
    }

    @MainActor
    private final class StopperRef {
        weak var value: Stopper?
    }

    @MainActor
    private final class HandsFreeRef {
        weak var value: HandsFree?
    }

    @MainActor
    private final class StartupHostRef {
        weak var value: LocalModelStartupHost?
    }

    private static func normalizeModelsRoot(_ rawPath: String) -> URL {
        let expanded = (rawPath as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
        if url.lastPathComponent == Decision2Model.eos.rawValue
            || url.lastPathComponent == Decision2Model.kai.rawValue {
            return url.deletingLastPathComponent()
        }
        return url
    }

    static func resolveModelsDirectory(_ args: Args) -> URL {
        if let cliPath = args.string("models-dir"), !cliPath.isEmpty {
            return normalizeModelsRoot(cliPath)
        }
        Env.loadDotEnv()
        if let envPath = ProcessInfo.processInfo.environment["SPACEWALK_MODELS_DIR"], !envPath.isEmpty {
            return normalizeModelsRoot(envPath)
        }
        return Decision2ModelStore.defaultCacheDirectory()
    }

    /// Sets everything up; the caller (Entry.runUI) owns the AppKit run loop.
    @MainActor
    /// - Parameter permissions: the double-clicked app passes its permission check, and the window that asks.
    ///   When a permission is lost, everything stops and only that window shows until it is back.
    static func setup(_ args: Args, permissions: (gate: PermissionGate, onboarding: OnboardingWindow)? = nil) async throws {
        UserDefaultsDecisionPreferenceStore.migrateVoiceDefaultsOnce()
        let ax = Permissions.accessibility(prompt: false) == .authorized
        if !ax { FileHandle.standardError.write(Data("warning: Accessibility not granted; focused fields and verifications will be unknown\n".utf8)) }

        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let log = try RunLog(runsRoot: cwd.appending(path: "runs"), redact: args.flag("redact"))
        // Press and hold is the default until a person explicitly selects another mode. A dry run, or a run from
        // a terminal, is press and hold unless `--always-on` says otherwise, whatever the person has saved: somebody
        // testing must not open the microphone of whoever sits at this Mac.
        Env.loadDotEnv()
        let staysDry = args.flag("dry-run") || LiveInput.staysDryRun()
        func holdSelected() -> Bool {
            let saved = UserDefaults.standard.object(forKey: RunUI.holdToTalkKey) as? Bool ?? true
            return args.flag("hold-to-talk") || (!args.flag("always-on") && (permissions == nil || staysDry || saved))
        }

        // Local-first Eos 0.8B backend + SwappableDecider router (never opens mic or downloads at launch).
        // Preserve fail-closed `EosDeciderConfig.effectiveCaptureMode == nil` whenever always-listening is
        // requested without `--experimental-always-listening` (never silently turn it into `.pushToTalk`).
        let modelsDir = resolveModelsDirectory(args)
        let eosBackend = FluidUseDecision2Backend(model: .eos, modelsRootDirectory: modelsDir)
        let experimentalAlwaysListening = args.flag("experimental-always-listening")
        // The panel's requests are typed, held, or let through by `SpokenCommand` (`VoiceLoop`), so every one of them
        // is a request already. Room speech never reaches the decider.
        let eosConfig = EosDeciderConfig(
            captureMode: holdSelected() || args.flag("panel") ? .pushToTalk : .alwaysListening,
            experimentalAlwaysListeningEnabled: experimentalAlwaysListening
        )
        let eosDecider = EosDecider(backend: eosBackend, config: eosConfig)
        let credentials = KeychainCredentialStore()
        let jevEndpoint = (try? JevEndpoint.current()) ?? .typesafe
        let swappableDecider = SwappableDecider.withHostedBackends(
            localDefault: eosDecider,
            credentials: credentials,
            auditLog: RunLogDeciderAuditLogger(runLog: log),
            jevEndpoint: jevEndpoint
        )

        let liveClient = try? JevClient(timeout: Config.liveDecisionTimeoutS, maxRetryDelayMs: Config.liveRetryDelayMs)
        let decider: any JevDeciding = if let liveClient {
            args.flag("no-cache") ? liveClient : JevCache(path: JevCache.livePath(cwd), live: liveClient)
        } else {
            UnconfiguredJevDecider()
        }
        let perception = MacPerception(log: log)
        // Fixed at launch: the "Live actions" switch is for the panel's requests, never for the older voice path.
        let executor = MacExecutor(mode: staysDry ? .dryRun : .live, log: log, resolver: perception, liveAllowed: LiveInput.isAllowed())
        // The executor decides: on a person's own Mac this is true whatever was asked for (`LiveInput`).
        let dryRun = executor.mode == .dryRun

        let audio = AudioInput()
        #if AUDIO_FEED
        if Run.testAudio {
            guard let path = args.string("audio-feed"), !path.isEmpty, args.flag("panel"),
                  !args.flag("no-overlay"), (args.string("ui") ?? "notch") == "notch" else {
                throw UsageError("Test audio requires a private folder and the notch panel.")
            }
            try audio.useTestAudio(folder: URL(fileURLWithPath: path), log: log)
        }
        #endif
        let speakEnabled = args.flag("no-speak") ? false : (args.flag("speak") ? true : Speaker.enabledByDefault)
        let speaker = Speaker(audio: audio, enabled: speakEnabled)
        let style: RunUI.Style = args.flag("no-overlay") ? .none : (RunUI.Style(rawValue: args.string("ui") ?? "notch") ?? .notch)
        let ui = RunUI(style: style, dryRun: dryRun, speaker: speaker)
        ui.trace = { kind, data in log.log("ui", { var d = data; d["what"] = .string(kind); return d }()) }
        let printer = args.flag("quiet") ? nil : EventPrinter()

        var cfg = CommandSession.Config()
        cfg.installedApps = InstalledApps.names()
        cfg.runningApps = Set(NSWorkspaceRunning.names())
        // Voice and the panel act one at a time; voice's pause, "stop" and corner reach the panel (#69).
        let acting = ActingLock()
        let session = CommandSession(decider: decider, perception: perception, executor: executor, log: log, config: cfg, lock: acting) { ev in
            printer?.print(ev)
            if let phrase = Speaker.phrase(for: ev) { speaker.say(phrase) }
            if let chime = Speaker.chime(for: ev) { speaker.chime(chime) }
            Task { @MainActor in ui.apply(ev) }
        }

        let kind = args.string("provider") ?? "dictation"
        let makeProvider: @Sendable (AudioInput) throws -> any SpeechProvider = { audio in
            switch kind {
            case "sfspeech": return try SFSpeechProvider(audio: audio)
            case "transcriber": return SpeechTranscriberProvider(audio: audio, module: .transcriber(fast: false))
            default: return SpeechTranscriberProvider(audio: audio, module: .dictation)
            }
        }
        let provider = try makeProvider(audio)
        // With the panel, what is said in one hold is a request for it, like a typed one. A spoken "stop"
        // still goes to the session, which stops the panel's task through the shared lock (#69).
        let typedRef = TypedPanelRef()
        let startupRef = StartupHostRef(), handsFreeRef = HandsFreeRef()
        let toPanel: @Sendable (String) -> Void = { words in
            Task { @MainActor in
                if let typed = typedRef.value {
                    guard SpeechTiming.current?.cancelled != true else { return }
                    if ui.controlAnswer(words) {
                        SpeechTiming.current?.continued()
                        return
                    }
                    if RecoveryCommand.parse(words) == .close, typed.window.isVisible,
                       typed.window.isKeyWindow || !ui.hasNotch {
                        await typed.stopIfActing()
                        typed.window.orderOut(nil)
                        ui.apply(.notice("Closed the panel."))
                        return
                    }
                    if !ui.hasNotch { typed.show() }   // nothing runs out of sight
                    // The chord ends on the first release. The other key can still be down.
                    let shortcut = startupRef.value?.shortcut ?? .defaultShortcut
                    let deadline = Mono.now() + 2
                    while !CGEventSource.flagsState(.hidSystemState).intersection(CGEventFlags(rawValue: UInt64(shortcut.cocoaFlagsRawValue))).isEmpty
                            || CGEventSource.keyState(.hidSystemState, key: CGKeyCode(shortcut.keyCode)) {
                        guard Mono.now() < deadline else {
                            ui.apply(.notice("Failed: Talk keys still held."))
                            return
                        }
                        do { try await Task.sleep(for: .milliseconds(10)) } catch { return }
                    }
                    typed.submit(words)
                } else { ui.apply(.notice(TypedPanelUI.notOpen)) }
            }
        }
        // Live mode (architecture 2026-12-19, sections 4-5): one context store every source writes into, and a decision
        // loop that wakes on words, screen changes and steps. Words go in as they are heard; the screen from key-down.
        let liveStore = ContextStore()
        // Off unless the "Live brain" setting is on. Opening it sends none of the person's words.
        let brain = LiveSession(store: credentials, costs: swappableDecider.costTracker, log: log)
        let opened = OSAllocatedUnfairLock(initialState: "")
        let liveRef = LiveLoopRef()
        let toLive: @Sendable (String) -> Void = { words in
            if RecoveryCommand.parse(words) == nil, let live = liveRef.loop { live.final(words) } else { toPanel(words) }
        }
        let loop = VoiceLoop(
            provider: provider,
            audio: audio,
            session: session,
            onStatus: { st in
                // Only words for SpaceWalk: hands-free, `text` is empty for everything else it hears.
                liveStore.write(words: st.holdToTalk || st.forMe ? st.text : "", isFinal: false)
                // Hands-free there is no key-down: the first words open the live brain's socket, and nothing of them goes out.
                if !st.holdToTalk, st.hearing, brain.isOn {
                    let phrase = st.utteranceId + (st.forMe ? " for me" : "")
                    if opened.withLock({ was in defer { was = phrase }; return was != phrase }) {
                        Task { if st.forMe { await brain.warm() } else { await brain.hear() } }
                    }
                }
                Task { @MainActor in
                    ui.apply(st)
                    startupRef.value?.updateVoiceHold(
                        listening: st.holdToTalk ? st.listening : st.forMe,
                        transcript: st.text,
                        level: st.level
                    )
                }
            },
            apps: args.flag("panel") ? InstalledApps.entries() : [],
            acceptsFollowUp: {
                guard let runner = await MainActor.run(body: { typedRef.value?.panel.host.runner }) else { return false }
                return await runner.acceptsFollowUp
            },
            replacement: makeProvider,
            onRequest: args.flag("panel") ? toLive : nil,
            onMute: { Task { @MainActor in handsFreeRef.value?.sleep(true) } },
            needsName: {
                guard let runner = await MainActor.run(body: { typedRef.value?.panel.host.runner }) else { return false }
                let state = await runner.state
                return state == .paused || state == .stopped
            },
            onWake: { Task { @MainActor in
                handsFreeRef.value?.sleep(false)
                ui.apply(.notice("I’m listening"))
            } },
            pick: { words in
                let picker = await MainActor.run { typedRef.value?.picker }
                return try? picker?.pick(words)
            },
            notice: { message in Task { @MainActor in ui.apply(.notice(message)) } },
            onNo: { Task { @MainActor in typedRef.value?.cards.decline() } }
        )
        // Hovering the notch suggests a phrase for the app in front (item 3d).

        let openMic: @MainActor () async throws -> Void = {
            let mic = await Permissions.requestMicrophone()
            guard mic == .authorized else {
                throw PushToTalkPermissionError.microphoneDenied
            }
            let speech = await Permissions.requestSpeech()
            guard speech == .authorized else {
                throw PushToTalkPermissionError.speechRecognitionDenied
            }
            do {
                try await loop.start()
            } catch {
                throw PushToTalkPermissionError.audioStartupFailed
            }
            if loop.isHoldToTalk {
                await loop.setPaused(true)
            }
        }

        let cliShortcut: PushToTalkShortcut?
        if let raw = args.string("hotkey") {
            guard let parsed = PushToTalkShortcut.parse(raw) else {
                throw UsageError("invalid --hotkey '\(raw)' (example: ctrl+shift+space)")
            }
            cliShortcut = parsed
        } else {
            cliShortcut = nil
        }

        let stopperRef = StopperRef()
        let startupHost = LocalModelStartupHost(
            backend: eosBackend,
            swappableDecider: swappableDecider,
            credentials: credentials,
            initialShortcut: cliShortcut,
            onShortcutChanged: { newShortcut in
                ui.hotKeyDisplay = newShortcut.display
                return stopperRef.value?.rebind(to: newShortcut) ?? false
            },
            openMicrophone: openMic,
            onNotice: { sentence in
                ui.apply(.notice(sentence))
                typedRef.value?.panel.host.handle(.notice(sentence))
            }
        )
        startupRef.value = startupHost
        let settingsHost = DecisionSettingsHost(
            swappableDecider: swappableDecider,
            credentials: credentials,
            preferenceStore: UserDefaultsDecisionPreferenceStore(),
            onSelectionChanged: {
                await startupHost.refreshDeciderSelection()
            }
        )
        await settingsHost.restoreAtLaunch()
        // Set-up comes first: until it is finished there is no panel, no talk key and no microphone.
        var firstSetUp = false
        if let permissions {
            ui.suspend()
            firstSetUp = await permissions.onboarding.run(settings: settingsHost)
            if !staysDry { await BrowserAutomation.setup() }
            if !staysDry { await SpotifyAutomation.setup() }
        }
        let hold = holdSelected()
        let settingsWindow = DecisionSettingsWindow(host: settingsHost)
        ui.onShowDecisionSettings = { choice in settingsWindow.show(selecting: choice) }
        ui.attach(
            loop: loop,
            session: session,
            startupHost: startupHost,
            settingsHost: settingsHost,
            experimentalAlwaysListening: experimentalAlwaysListening
        )

        // The agent panel over the typed loop and the real runner (wiring card, item 2). Off unless
        // --panel: see TypedPanelUI for what stays refused until the VM checks. Without Input
        // Monitoring it is nil and the voice loop runs alone.
        //
        // The panel looks and resolves through its own perception. A MacPerception holds one pinned
        // app and one table of element ids, reset by every look, so sharing it with voice would let
        // one loop's look move the other's pin or turn its ids stale. Its executor resolves against
        // that perception. It is used only for a request that started live (`RequestExecutor`).
        let panelPerception = args.flag("panel") ? MacPerception(log: log, screen: ScreenReader(
            blackout: Blackout(apps: Blackout.defaultApps.union(Config.denyApps)), framesPerSecond: 2, background: true)) : nil
        let handsFree = args.flag("panel") ? HandsFree(isOn: !hold, loop: loop, startup: startupHost, log: log) : nil
        handsFreeRef.value = handsFree
        ui.handsFree = handsFree
        let typed = panelPerception.flatMap { panelPerception in
            TypedPanelUI(
                perception: panelPerception,
                hardPlanner: HardPlanner(store: credentials, costs: swappableDecider.costTracker, context: liveStore,
                                         preferred: { await swappableDecider.activeBackend },
                                         front: { await panelPerception.hardFront() },
                                         capture: { await panelPerception.hardPicture($0) }, brain: brain, tape: .microphone),
                decider: swappableDecider,
                inner: MacExecutor(mode: staysDry ? .dryRun : .live, log: log, resolver: panelPerception,
                                   writer: ComposeWriter(store: credentials, costs: swappableDecider.costTracker)),
                lock: acting,
                ui: ui,
                startup: startupHost,
                settings: settingsHost,
                handsFree: handsFree,
                onOpenDecisionSettings: { settingsWindow.show(selecting: .luna) },
                dryRun: dryRun,
                log: log
            )
        }
        typedRef.value = typed
        if let typed, dryRun, !staysDry {
            ui.onSetLive = { on, stillHere in
                let why = await typed.setLive(on, stillHere: stillHere)
                log.log("live_switch", ["on": .bool(on && why == nil)])
                return why
            }
            ui.onLiveDialog = { typed.makeRoomForDialog($0) }
            typed.offerLive { ui.toggleLive() }
        }
        if typed != nil, ui.hasNotch { handsFree?.perception = panelPerception }
        if let typed { ui.onShowPanel = { typed.open() }; ui.bindNotch(typed.panel.host, handsFree: handsFree) }
        else if args.flag("panel") { ui.apply(.notice(TypedPanelUI.needsInputMonitoring)) }

        let stopper = Stopper(loop: loop, session: session, speaker: speaker, log: log, typed: typed, startupHost: startupHost)
        if let typed, let panelPerception, !args.flag("no-live") {
            let feed = LiveFeed(store: liveStore, perception: panelPerception, log: log)
            let talkHeld = OSAllocatedUnfairLock(initialState: false)
            let live = LiveDecisionLoop(store: liveStore, picker: typed.picker, apps: typed.apps, log: log,
                keysHeld: { talkHeld.withLock { $0 } },
                mayStart: {
                    // After a takeover or a stop, hands-free words must name SpaceWalk first: nothing starts early then.
                    if await MainActor.run(body: { handsFreeRef.value?.sleeping == true || handsFreeRef.value?.otherAppHasMic == true }) { return false }
                    guard !hold, let runner = await MainActor.run(body: { typedRef.value?.panel.host.runner }) else { return true }
                    let state = await runner.state
                    return state != .paused && state != .stopped
                },
                dispatch: { request in
                    guard request.early else { return toPanel(request.words) }
                    // The leading clause opens or switches an app, or opens a tab with no key held: it needs no key-up.
                    let task = await MainActor.run { () -> Task<Void, Never>? in
                        guard let typed = typedRef.value else { return nil }
                        if !ui.hasNotch { typed.show() }
                        typed.submit(request.words)
                        return typed.panel.host.pending
                    }
                    await task?.value
                })
            await live.start()
            liveRef.loop = live
            stopper.onHoldBegan = {
                talkHeld.withLock { $0 = true }
                if brain.isOn { VoiceTape.microphone.open() } else { VoiceTape.microphone.clear() }
                Task { await brain.warm() }
                Task { await live.begin() }
                Task { @MainActor in feed.holdBegan() }
            }
            stopper.onHoldEnded = {
                talkHeld.withLock { $0 = false }
                VoiceTape.microphone.shut()
                Task { @MainActor in feed.holdEnded() }
            }
            // Always on: the feed runs all the time, on changes.
            let follow = handsFree?.objectWillChange.sink { [weak handsFree] _ in
                DispatchQueue.main.async { MainActor.assumeIsolated { feed.setContinuous(handsFree?.mode == .always && handsFree?.sleeping != true) } }
            }
            feed.setContinuous(handsFree?.mode == .always && handsFree?.sleeping != true)
            Run.liveMode = (feed, live, follow)
        }
        stopper.handsFree = handsFree
        stopper.onInactive = { ui.turnOffLive() }
        stopper.onHeard = { ui.heard(keyUp: $0) }
        stopperRef.value = stopper
        let regConflict = stopper.install(shortcut: startupHost.shortcut)
        handsFree?.checkAway()
        startupHost.noteRegistrationConflict(regConflict)
        ui.hotKeyDisplay = stopper.hotKey.display
        // With the panel open its perception is the one kept warm; the voice one is only told what is out of date.
        let watcher = if typed != nil, let panelPerception { PerceptionWatcher(perception: panelPerception, others: [perception]) }
                      else { PerceptionWatcher(perception: perception) }
        watcher.onFocusChange = { [weak handsFree] in handsFree?.focusChanged() }
        watcher.start()

        if hold {
            // Press and hold never opens the microphone at launch; the first press after Eos is
            // `.ready` (or a valid hosted decider is selected) opens it lazily.
            await loop.setHoldToTalk(true)
        }

        let startupWindow = (typed == nil && style != .none)
            ? StartupOverlayWindow(host: startupHost, onOpenDecisionSettings: { settingsWindow.show(selecting: .luna) })
            : nil
        startupHost.startAtLaunch()
        if firstSetUp, settingsHost.activeChoice == .eos {   // they chose the local model, so it may download now
            Task {
                await startupHost.activeTask?.value
                if startupHost.state == .notInstalled { startupHost.setup() }
            }
        }
        if handsFree == nil, !hold {
            Task { @MainActor in
                await startupHost.activeTask?.value
                await startupHost.refreshDeciderSelection()
                guard experimentalAlwaysListening || startupHost.hostedDeciderReady else {
                    let msg = "Always-listening isn't enabled for the local model yet. Hold \(stopper.hotKey.display) to talk, or choose a hosted model."
                    ui.apply(.notice(msg))
                    typed?.panel.host.handle(.notice(msg))
                    return
                }
                _ = await startupHost.beginPushToTalkPress()
            }
        }

        let keys = hold ? "hold \(stopper.hotKey.display) to talk" : "\(stopper.hotKey.display) \(handsFree == nil ? "pauses" : "mutes")"
        let backendSummary = liveClient.map { "Jev via \($0.endpoint.summary)" } ?? "local Eos 0.8B"
        print("listening (\(provider.name)); \(keys), mouse to the top-left corner stops, say \"stop\" to cancel, \"what can I say?\" for examples; \(backendSummary); log \(log.directory.lastPathComponent)")
        ui.resume()

        Run.live = Live(log: log, decider: decider, swappableDecider: swappableDecider, startupHost: startupHost,
                        startupWindow: startupWindow, settingsHost: settingsHost, settingsWindow: settingsWindow,
                        perception: perception, executor: executor, audio: audio,
                        speaker: speaker, ui: ui, session: session, loop: loop, stopper: stopper, watcher: watcher,
                        typed: typed)
        Run.handsFree = handsFree

        if let permissions {
            let (gate, onboarding) = permissions
            Run.permissions = permissions
            let follow: @MainActor (Bool) -> Void = { open in
                log.log("permissions", ["all_on": .bool(open), "missing": .array(gate.missing.map { .string($0.rawValue) })])
                stopper.setShut(!open); handsFree?.shut = !open
                if open {
                    onboarding.hide(); ui.resume(); typed?.show(); ui.restoreLive()
                } else {
                    ui.turnOffLive(notice: "Live actions turned off because a permission was switched off.")
                    typed?.window.orderOut(nil); settingsWindow.close(); ui.suspend()
                    Task { await typed?.stopIfActing(); if loop.isHoldToTalk { await loop.setPaused(true) } }
                    onboarding.present(settings: settingsHost, permissionsOnly: true)
                }
            }
            gate.onChange = follow
            onboarding.onClose = { onboarding.hide() }   // the menu's "Show panel" brings it back
            if let typed { ui.onShowPanel = { gate.isOpen ? typed.open() : onboarding.show() } }
            if !gate.isOpen { follow(false) }   // lost while the app was starting
            // Live from here on, at this launch and the next ones, unless the person turns it off.
            ui.liveByDefault = true
            handsFree?.onBack = { ui.restoreLive() }
            ui.restoreLive()
        }
        if let handsFree {
            await startupHost.refreshDeciderSelection()
            if permissions != nil, !staysDry, Bundle.main.bundleIdentifier == BundleLaunch.bundleId {
                monitorExit(log: log)
            }
            handsFree.start()
        }

        // Quit from the status menu: tear down in order, then leave the run loop.
        // Everything leaves the screen first: the recognizer can take seconds to stop, or hang, and a
        // notch that stays up looks like an app that did not quit. After 2 s it quits whatever is left.
        ui.onQuit = {
            ui.onQuit = {}
            stopMonitor()
            permissions?.gate.onChange = nil; permissions?.onboarding.hide()
            handsFree?.stop(); ui.close(); typed?.close(); startupWindow?.close(); settingsWindow.close()
            stopper.functionShortcut.stop(); watcher.stop(); speaker.stop()
            log.log("quit", [:])
            let finish: @MainActor () -> Void = {
                log.close()
                if let cache = decider as? JevCache { try? cache.save() }
                NSApp.terminate(nil)
            }
            Task { await typed?.stopIfActing(); await loop.stop(); finish() }
            Task { try? await Task.sleep(for: .seconds(2)); finish() }
        }
    }
}

/// Global stop paths: ⌃⌥Space toggles pause; the pointer parked in the top-left corner for
/// 300 ms pauses and cancels (a physical panic path that needs no permissions).
final class Stopper: @unchecked Sendable {
    let loop: VoiceLoop
    let session: CommandSession
    let speaker: Speaker
    let log: RunLog
    /// The agent panel's runner, when `--panel` is on: the corner panic stops its task too.
    let typed: TypedPanelUI?
    let startupHost: LocalModelStartupHost?
    /// The person left the Mac (see `watchForInactive`): live actions must not outlast them.
    @MainActor var onInactive: (() -> Void)?
    /// The talk key came up after something was said, with when: the notch answers before the words are final.
    @MainActor var onHeard: ((TimeInterval) -> Void)?
    /// Live mode: the talk key went down (a hold starts) or came up. Screen reading starts at the first.
    var onHoldBegan: (@Sendable () -> Void)?
    var onHoldEnded: (@Sendable () -> Void)?
    /// Hands-free listening, with the panel: the key mutes it and the corner cancels the task, and it closes while nobody is here.
    @MainActor weak var handsFree: HandsFree?
    private var eventHandlerRef: EventHandlerRef?
    @MainActor lazy var functionShortcut = FunctionShortcut()
    private var hotKeyRef: EventHotKeyRef?
    private var monitor: Any?
    private var cornerSince: TimeInterval?
    private var timer: Timer?
    private var lastToggle: TimeInterval = 0
    private let blockedDebounce = OSAllocatedUnfairLock(initialState: 0.0)
    private let currentHotKey = OSAllocatedUnfairLock(initialState: PushToTalkShortcut.defaultShortcut)

    init(loop: VoiceLoop, session: CommandSession, speaker: Speaker, log: RunLog, typed: TypedPanelUI? = nil,
         startupHost: LocalModelStartupHost? = nil) {
        self.loop = loop; self.session = session; self.speaker = speaker; self.log = log; self.typed = typed
        self.startupHost = startupHost
    }

    var hotKey: PushToTalkShortcut {
        currentHotKey.withLock { $0 }
    }

    @MainActor
    @discardableResult
    func install(shortcut: PushToTalkShortcut) -> Bool {
        var specs = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                     EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let installed = InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let userData else { return noErr }
            let me = Unmanaged<Stopper>.fromOpaque(userData).takeUnretainedValue()
            let down = event.map { GetEventKind($0) == UInt32(kEventHotKeyPressed) } ?? true
            Task { if down { await me.keyDown(source: "carbon") } else { await me.keyUp(source: "carbon") } }
            return noErr
        }, 2, &specs, selfPtr, &eventHandlerRef)
        let conflicted = rebind(to: shortcut, handlerStatus: installed)
        watchForInactive()

        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.pollHeldKey(self.hotKey.keyCode)
            let p = NSEvent.mouseLocation
            let inCorner = NSScreen.screens.contains { s in p.x <= s.frame.minX + 2 && p.y >= s.frame.maxY - 2 }
            if inCorner {
                if let since = cornerSince, Mono.now() - since >= 0.3 { cornerSince = .infinity; Task { await self.panic() } }
                else if cornerSince == nil { cornerSince = Mono.now() }
            } else { cornerSince = nil }
        }
        return conflicted
    }

    /// Re-registers the global Carbon hot key and `NSEvent` monitor for `shortcut` live with no
    /// restart. Returns `true` if Carbon reports `eventHotKeyExistsErr`.
    @MainActor
    @discardableResult
    func rebind(to shortcut: PushToTalkShortcut, handlerStatus: OSStatus = noErr) -> Bool {
        if let existing = hotKeyRef {
            UnregisterEventHotKey(existing)
            hotKeyRef = nil
        }
        if let existingMonitor = monitor {
            NSEvent.removeMonitor(existingMonitor)
            monitor = nil
        }
        currentHotKey.withLock { $0 = shortcut }

        let id = EventHotKeyID(signature: OSType(0x4A455643) /* JEVC */, id: 1)
        let installedFn = (shortcut.isControlFn || handsFree?.perception != nil) && functionShortcut.install(self)
        let registered = shortcut.isControlFn ? (installedFn ? noErr : OSStatus(eventHotKeyExistsErr)) : RegisterEventHotKey(shortcut.keyCode, shortcut.carbonModifiers, id, GetApplicationEventTarget(), 0, &hotKeyRef)
        let hasInputMonitoring = Permissions.inputMonitoring() == .authorized
        let secureInput = IsSecureEventInputEnabled()
        hold.withLock {
            $0 = (physicalDown: false, activeHold: false, preparing: false, since: 0.0, pollUsable: hasInputMonitoring, misses: 0)
        }
        let wantedFlags = shortcut.flags
        let wantedCode = UInt16(shortcut.keyCode)
        monitor = shortcut.isControlFn ? nil : NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] ev in
            guard ev.keyCode == wantedCode else { return }
            if ev.type == .keyDown {
                guard !ev.isARepeat, ev.modifierFlags.intersection([.control, .option, .shift, .command]) == wantedFlags else { return }
                Task { await self?.keyDown(source: "monitor") }
            } else {
                Task { await self?.keyUp(source: "monitor") }   // whatever the modifiers do: they often come up first
            }
        }
        log.log("hotkey_install", [
            "hotkey": .string(shortcut.display),
            "carbon_handler": .number(Double(handlerStatus)),
            "carbon_register": .number(Double(registered)),
            "monitor": .bool(monitor != nil),
            "input_monitoring": .bool(hasInputMonitoring),
            "secure_input": .bool(secureInput),
        ])
        if shortcut.isControlFn && !installedFn {
            startupHost?.postNotice("Control+Fn is unavailable. Choose another talk key in the menu.")
        } else if registered != noErr && !hasInputMonitoring {
            startupHost?.postNotice(
                "SpaceWalk can't hear \(shortcut.display) because another app is using that key and Input Monitoring is off. Turn on Input Monitoring for SpaceWalk in System Settings > Privacy & Security, or pick another push-to-talk key."
            )
        } else if secureInput {
            startupHost?.postNotice(
                "macOS Secure Keyboard Entry is active in another app (such as Terminal or a password field), which blocks \(shortcut.display) while that app is in front."
            )
        }
        return registered == OSStatus(eventHotKeyExistsErr)
    }

    /// A permission is missing: the key does nothing, so the microphone can't open.
    func setShut(_ on: Bool) { shut.withLock { $0 = on } }
    private let shut = OSAllocatedUnfairLock(initialState: false)

    func hotKeyHit(source: String) async {
        let now = Mono.now()
        log.log("hotkey", ["source": .string(source), "debounced": .bool(now - lastToggle < 0.3)])
        guard now - lastToggle >= 0.3 else { return }
        lastToggle = now
        await togglePause()
    }

    @MainActor func toggleAlwaysOn(_ mic: HandsFree) async {
        guard !mic.shut, !mic.isAway else { return }
        hold.withLock { $0.physicalDown = false; $0.activeHold = false }
        await loop.setPaused(true, cancel: false)
        let next: HandsFree.Mode = mic.mode == .always ? .off : .always
        UserDefaults.standard.set(next == .off, forKey: RunUI.holdToTalkKey)
        await mic.select(next)
    }

    func togglePause() async {
        if let handsFree = await handsFree {
            let muted = await MainActor.run { handsFree.toggleMute(); return handsFree.muted }
            speaker.chime(muted ? .paused : .listening)
            return
        }
        let paused = loop.isPaused
        await loop.setPaused(!paused)
        // A chime, not "Listening": speech mutes the mic for about a second (item 3a).
        speaker.chime(paused ? .listening : .paused)
    }

    // MARK: Hold-to-talk (item 3c)

    /// Tracks physical key state separately from an active `VoiceLoop` hold so releasing the key
    /// while macOS is showing a first-time Microphone/Speech permission dialog never leaves the
    /// microphone stuck open after the dialog closes.
    private let hold = OSAllocatedUnfairLock(
        initialState: (physicalDown: false, activeHold: false, preparing: false, since: 0.0, pollUsable: false, misses: 0)
    )

    func keyDown(source: String) async {
        guard !shut.withLock({ $0 }) else { return }
        guard loop.isHoldToTalk else { await hotKeyHit(source: source); return }   // toggle mode, as before
        let shouldPrepare = hold.withLock { h -> Bool in
            guard !Task.isCancelled else { return false }
            h.physicalDown = true
            guard !h.activeHold, !h.preparing else { return false }
            h.preparing = true
            return true
        }
        guard shouldPrepare else { return }

        if let startupHost {
            let now = Mono.now()
            let recentlyBlocked = blockedDebounce.withLock { last -> Bool in
                now - last < 0.25
            }
            if recentlyBlocked {
                hold.withLock { $0.preparing = false; $0.physicalDown = false }
                return
            }
            let outcome = await startupHost.beginPushToTalkPress()
            if case .blocked(let sentence) = outcome {
                blockedDebounce.withLock { $0 = Mono.now() }
                hold.withLock { $0.preparing = false; $0.physicalDown = false }
                log.log("hotkey", ["source": .string(source), "hold": .string("blocked"), "reason": .string(sentence)])
                return
            }
        }

        let hasInputMonitoring = Permissions.inputMonitoring() == .authorized
        let activated = hold.withLock { h -> Bool in
            h.preparing = false
            guard h.physicalDown else { return false }
            h.activeHold = true
            h.since = Mono.now()
            h.misses = 0
            h.pollUsable = hasInputMonitoring
            return true
        }
        guard activated else {
            let readyMsg = "Microphone is ready. Hold \(hotKey.display) while speaking."
            await MainActor.run { startupHost?.postNotice(readyMsg) }
            log.log("hotkey", ["source": .string(source), "hold": .string("released_during_setup")])
            return
        }

        // Can the poll read the key? Only trust it when Input Monitoring is authorized and it sees the key down now.
        if !hasInputMonitoring || !CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(hotKey.keyCode)) {
            hold.withLock { $0.pollUsable = false }
        }
        log.log("hotkey", ["source": .string(source), "hold": .string("down")])
        onHoldBegan?()
        speaker.chime(.listening)
        // The key can still come up between the check above and here. Its `holdEnded` found nothing to end.
        let held: @Sendable () -> Bool = { [hold] in hold.withLock { $0.activeHold } }
        while await !loop.holdBegan(while: held) {
            guard held() else {
                log.log("hotkey", ["source": .string(source), "hold": .string("released_before_listening")])
                return
            }
            if loop.microphoneFailed {
                hold.withLock { $0.activeHold = false }
                log.log("hotkey", ["source": .string(source), "hold": .string("microphone_failed")])
                await MainActor.run { startupHost?.postNotice("SpaceWalk couldn't turn on the microphone. Check that one is connected, then try again.") }
                return
            }
            // Pressed again while the last hold is still taking its final words: listen as soon as it has closed.
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    func cancelFunctionHold() {
        let active = hold.withLock { h -> Bool in
            h.physicalDown = false
            defer { h.activeHold = false }
            return h.activeHold
        }
        // Discard the utterance without committing a final segment on release.
        if active {
            VoiceTape.microphone.clear()
            Task { await loop.setPaused(true, cancel: false) }
        }
    }

    func keyUp(source: String) async {
        guard loop.isHoldToTalk else { return }
        let ended = hold.withLock { h -> Bool in
            h.physicalDown = false
            guard h.activeHold else { return false }
            h.activeHold = false
            return true
        }
        guard ended else { return }
        let up = Mono.now()
        onHoldEnded?()
        // Before anything that waits: the recognizer takes up to 600 ms more to finish the words.
        if loop.heardSpeech { Task { @MainActor in self.onHeard?(up) } }
        log.log("hotkey", ["source": .string(source), "hold": .string("up")])
        // No chime here: people let go on the last syllable, and a chime would mute it.
        await loop.holdEnded(at: up)
    }

    /// A release both paths missed (a key-up swallowed by another app's event tap) would leave
    /// the mic open: the timer checks that a held key is still down.
    private func pollHeldKey(_ keyCode: UInt32) {
        // Without Input Monitoring the key can't be read, but its modifiers can: once they were seen down,
        // all of them up means the hand is off the shortcut.
        let wanted = hotKey.flags.intersection([.control, .option, .shift, .command])
        let modifiers = NSEvent.modifierFlags.intersection(wanted)
        let released = hold.withLock { h -> Bool in
            guard h.activeHold, Mono.now() - h.since > 0.3 else { modifiersSeen = false; return false }
            if !wanted.isEmpty, modifiers == wanted { modifiersSeen = true }
            let down = hotKey.isControlFn ? NSEvent.modifierFlags.isSuperset(of: [.control, .function]) : h.pollUsable ? CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(keyCode)) : !(modifiersSeen && modifiers.isEmpty)
            if down { h.misses = 0; return false }
            h.misses += 1
            return h.misses >= 2
        }
        if released { Task { await keyUp(source: "poll") } }
    }
    /// Only the poll's timer (main thread) uses it.
    private nonisolated(unsafe) var modifiersSeen = false

    /// The screen locked, the Mac is going to sleep or another user took over: nobody is holding the key.
    /// The words are dropped, not sent.
    private func wentInactive() async {
        hold.withLock { $0.physicalDown = false; $0.activeHold = false }
        guard !loop.isPaused else { return }
        log.log("hotkey", ["hold": .string("closed_inactive")])
        await loop.setPaused(true)
    }

    @MainActor
    private func watchForInactive() {
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification] {
            workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                MainActor.assumeIsolated { self.onInactive?(); self.handsFree?.setAway(true, because: Self.away(name)) }
                Task { await self.wentInactive() }
            }
        }
        for name in [NSWorkspace.sessionDidBecomeActiveNotification, NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.handsFree?.setAway(false, because: Self.away(name)) }
            }
        }
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handsFree?.setAway(false, because: "locked") }
        }
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated { self.onInactive?(); self.handsFree?.setAway(true, because: "locked") }
            Task { await self.wentInactive() }
        }
    }

    /// Leaving and coming back share a name, so waking a locked Mac doesn't open the microphone.
    private static func away(_ name: Notification.Name) -> String {
        switch name {
        case NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification: "another user"
        case NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification: "screen asleep"
        default: "asleep"
        }
    }

    func panic() async {
        guard !loop.isPaused else { await typed?.stopIfActing(); return }
        speaker.stop()
        await session.cancelAll(.mouseCorner)   // stops the panel's task too, through the shared lock
        if await handsFree?.isOn != true { await loop.setPaused(true) }
        speaker.say("Stopped")
    }
}

/// What the overlay shows. Filled by RunUI from loop status and session events.
struct OverlayModel: Equatable {
    struct Chip: Equatable {
        enum State { case running, verified, unknown, failed }
        var label: String
        var state: State
    }
    var rawText = ""
    var consumed = ""
    var listening = false
    var micLoud = false
    var level: Float = 0
    var statusLine = ""
    var pending: String?
    var badgeCount = 0
    var chips: [Chip] = []
    var dryRun = false
    /// SpaceWalk clicks and types for real.
    var live = false
    var hotKey = PushToTalkShortcut.defaultShortcut.display
    /// The words may be addressed to the computer (a decision other than chatter), or "Show all
    /// speech" is on. The transcript opens the notch only then (item 1c).
    var engaged = false
    /// The action a clause will run once the words stop, drawn as a ghost chip (item 1b).
    var armed: String?
    /// Jev is unreachable, in a few words (item 3b).
    var offline: String?
    /// Example phrases answering "what can I say?" (item 3d).
    var help: [String]?
    /// A short message that is not a decision: an undo that cannot run, a lapsed confirmation.
    var notice: String?
    var holdToTalk = false
    /// Paused by the user. Between holds, hold-to-talk is idle, not paused: results still show.
    var paused: Bool { !listening && !holdToTalk }
    /// True while there is something to show; the notch collapses after a short delay when this
    /// goes false.
    var active: Bool {
        (engaged && !rawText.isEmpty) || pending != nil || badgeCount > 0 || !chips.isEmpty || armed != nil || help != nil || notice != nil
            || (offline != nil && !rawText.isEmpty)
    }
}

@MainActor
protocol OverlayRenderer: AnyObject {
    func render(_ m: OverlayModel)
    func show()
    func hide()
    var isVisible: Bool { get }
}

/// Overlay state, the status-bar item, and the badge overlay (plan Phase 3, section 8.3).
/// The transcript itself is drawn by a renderer: the notch (default) or the pill (`--ui pill`).
@MainActor
final class RunUI: NSObject {
    enum Style: String { case notch, pill, none }
    static let holdToTalkKey = "holdToTalk"
    static let showAllSpeechKey = "showAllSpeech"
    static let liveOffKey = "liveActionsOff"
    private var renderer: (any OverlayRenderer)?
    private var statusItem: NSStatusItem?
    let badges = BadgeOverlay()
    private let speaker: Speaker
    private weak var loop: VoiceLoop?
    private weak var session: CommandSession?
    private weak var startupHost: LocalModelStartupHost?
    private weak var settingsHost: DecisionSettingsHost?
    private var experimentalAlwaysListening = false
    var handsFree: HandsFree?
    private var notchListening: AnyCancellable?
    var onQuit: (() -> Void)?
    /// Set when the agent panel is there to show.
    var onShowPanel: (() -> Void)?
    /// Turns live actions on or off; returns why it could not. Nil when there is no switch to offer.
    /// The second argument says whether the person has been at the Mac since they confirmed.
    var onSetLive: ((Bool, @escaping @MainActor () -> Bool) async -> String?)?
    /// A dialog about live actions opens (true) or has closed (false): the panel floats above dialogs.
    var onLiveDialog: ((Bool) -> Void)?
    private var timesAway = 0
    /// The double-clicked app, once onboarding is finished: live actions are on unless the person turned them off.
    var liveByDefault = false
    /// Opens the "Decision model…" settings window (optionally pre-selecting a provider).
    var onShowDecisionSettings: ((DecisionChoice?) -> Void)?
    var hotKeyDisplay = PushToTalkShortcut.defaultShortcut.display { didSet { model.hotKey = hotKeyDisplay } }
    var trace: ((String, [String: JSONValue]) -> Void)? { didSet { (renderer as? NotchWindow)?.trace = trace } }
    /// A phrase to suggest when the pointer rests on the notch (item 3d).
    var hoverHint: (() -> String?)? { didSet { (renderer as? NotchWindow)?.hoverHint = hoverHint } }
    private var model = OverlayModel()
    private var chipsUtterance = ""
    /// "Show all speech": chatter opens the notch too (the old behavior), to watch what it hears.
    private var showAllSpeech = UserDefaults.standard.bool(forKey: RunUI.showAllSpeechKey)
    /// The status menu's "Recent actions", newest first.
    private var recent: [(label: String, state: OverlayModel.Chip.State, at: Date)] = []
    /// The action running now, and the last one that can be undone (the session's rule, mirrored
    /// here so the menu item can say what it would undo).
    private var running: (label: String, action: Action)?
    private var undoLabel: String?
    private var helpClear: Task<Void, Never>?
    private var noticeClear: Task<Void, Never>?
    private var heardClear: Task<Void, Never>?
    private var statusKey = ""
    private var closed = false
    private var suspended = false

    init(style: Style, dryRun: Bool, speaker: Speaker) {
        self.speaker = speaker
        super.init()
        model.dryRun = dryRun; model.live = !dryRun
        model.engaged = showAllSpeech
        switch style {
        case .notch: renderer = NotchWindow()
        case .pill: renderer = PillWindow()
        case .none: renderer = nil
        }
        buildStatusItem()
    }

    func attach(
        loop: VoiceLoop,
        session: CommandSession,
        startupHost: LocalModelStartupHost? = nil,
        settingsHost: DecisionSettingsHost? = nil,
        experimentalAlwaysListening: Bool = false
    ) {
        self.loop = loop
        self.session = session
        self.startupHost = startupHost
        self.settingsHost = settingsHost
        self.experimentalAlwaysListening = experimentalAlwaysListening
        (renderer as? NotchWindow)?.onClick = { [weak self] in
            guard let self else { return }
            // With the panel a click only opens it: "Show" on a waiting card uses this too, and must not mute.
            if let onShowPanel { onShowPanel() } else { toggleListening() }
        }
    }

    func controlAnswer(_ words: String) -> Bool {
        guard !closed, !suspended, let notch = renderer as? NotchWindow else { return false }
        return notch.control(words)
    }

    var hasNotch: Bool { renderer is NotchWindow }

    /// Connects the notch to the panel's task and to listening. Every button does what the panel's own does.
    func bindNotch(_ host: PanelHost, handsFree: HandsFree?) {
        guard let notch = renderer as? NotchWindow else { return }
        host.onDisplay = { [weak notch] text, labels, count in
            if let text { notch?.stream(text, labels, count) }
            else { notch?.beginRequest() }
        }
        notch.onStop = { host.stopAll() }
        notch.handsFree = handsFree
        notch.onMute = { handsFree?.setMuted(true) }
        notchListening = handsFree?.objectWillChange.sink { [weak self, weak notch, weak handsFree] in
            Task { @MainActor in
                guard let notch, let handsFree else { return }
                if handsFree.mode == .always, !notch.isVisible, let self, !self.suspended, !self.closed { notch.show() }
                notch.updateMode()
                notch.microphoneApp = handsFree.otherApp?.name
                notch.callPaused = handsFree.isOn && !handsFree.muted && handsFree.otherAppHasMic
            }
        }
        followTask(host, notch)
    }

    /// The talk key came up at `up` (on the `Mono` clock) with something said. The notch shows it at once, and
    /// the request's first stage takes over. Nothing may follow (only noise was heard), so it lapses by itself.
    func heard(keyUp up: TimeInterval) {
        guard !closed, !suspended, let notch = renderer as? NotchWindow else { return }
        speechEnd = up
        notch.heard = true
        let ms = (Mono.now() - up) * 1000
        RequestTimeline.heard(keyUp: up, ms: ms)
        trace?("heard", ["ms": .number(ms.rounded())])
        heardClear?.cancel()
        heardClear = Task { [weak notch] in
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled else { return }
            notch?.heard = false
        }
    }

    /// Re-armed after every change. Only `activity` and `stage` are read inside the tracking, as in `CardWindow.watch`.
    private func followTask(_ host: PanelHost, _ notch: NotchWindow) {
        guard !closed else { return }
        let (activity, stage, plan) = withObservationTracking { (host.activity, host.stage, host.plan) } onChange: { [weak self, weak host, weak notch] in
            Task { @MainActor in if let self, let host, let notch { self.followTask(host, notch) } }
        }
        let was = notch.task
        notch.task = switch activity {
        case .thinking: stage ?? "Thinking…"
        case .acting(let step), .showing(let step): step.isEmpty ? "Working" : step
        default: nil
        }
        if let plan, notch.task != nil { notch.showPlan(plan) }
        notch.checklist = notch.task == nil ? nil : plan?.line
        if let task = notch.checklist ?? notch.task {
            if task != lastStage {
                if was == nil { speechEnd = lastLoud ?? speechEnd }
                recordNotch(task, state: "working", code: "step")
            }
            lastStage = task
        } else {
            lastStage = nil
        }
        if was != nil, activity == .ready {
            loop?.answered()
            notch.finish(host.notice, unverified: host.hasUnverifiedStep)
            if let notice = host.notice {
                if notice != model.notice { recordNotice(notice) }
            } else {
                recordNotch(host.hasUnverifiedStep ? "Not checked" : "Done",
                            state: host.hasUnverifiedStep ? "not_checked" : "done", code: "finished")
            }
            speechEnd = nil
        }
        if case .stopped = activity {
            if !notch.stopped { notch.finish("Stopped", unverified: false) }
            notch.stopped = true
        } else { notch.stopped = false }
        if case .paused(_, let reason) = activity { notch.pauseReason = reason } else { notch.pauseReason = nil }
    }

    func show() { renderer?.show(); render() }

    /// Quitting: the notch, the badges and the menu bar icon go, and no late event brings them back.
    func close() {
        closed = true
        renderer?.hide()
        badges.show([])
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
        statusItem = nil
    }

    /// A permission is missing: the notch and the badges go until it is back. Only the menu bar icon stays.
    func suspend() { suspended = true; renderer?.hide(); badges.show([]) }
    func resume() { suspended = false; show() }

    // MARK: Inputs

    func apply(_ st: VoiceLoop.Status) {
        guard !closed else { return }
        if !st.holdToTalk { lastLoud = st.lastLoudAt }
        model.rawText = st.text; model.listening = st.listening; model.micLoud = st.micLoud; model.level = st.level
        model.holdToTalk = st.holdToTalk
        if st.forMe { model.engaged = true }
        if st.text.isEmpty { model.consumed = "" }
        if st.utteranceId != chipsUtterance, !st.text.isEmpty {
            // A new utterance: the last one's chips, status, and examples make way once new words
            // arrive, and the notch waits to hear something like a command before it opens.
            chipsUtterance = st.utteranceId
            model.chips = []; model.statusLine = ""; model.help = nil
            model.engaged = showAllSpeech || st.forMe
        }
        render()
    }

    func apply(_ ev: SessionEvent) {
        guard !closed else { return }
        switch ev {
        case .transcript(_, _, let c, _): model.consumed = c
        case .deciding: break   // routine and never shown: at one every ~110 ms it read as flicker
        case .decided(let d, _, _):
            if Feedback.engages(d.outcome) { model.engaged = true }
            if let line = Feedback.statusLine(for: d.outcome, reasons: d.reasons) { model.statusLine = line }
        case .armed(let c): model.armed = c?.humanLabel
        case .dispatched(_, let c):
            model.armed = nil   // the running chip takes the ghost chip's place
            model.engaged = true
            model.statusLine = ""   // the chip carries it; the verification fills this in
            model.chips.append(.init(label: c.humanLabel, state: .running))
            if model.chips.count > 4 { model.chips.removeFirst() }
            badges.show([]); model.badgeCount = 0
            running = (c.humanLabel, c.action)
            recent.insert((c.humanLabel, .running, Date()), at: 0)
            if recent.count > 8 { recent.removeLast() }
        case .executed(_, let o):
            // Only the voice path has a running chip. A step of the panel's request is on the notch already (`followTask`).
            if running != nil { model.statusLine = "\(o.result.detail)\(o.verification.observed.isEmpty ? "" : " · \(o.verification.observed)")" }
            let state: OverlayModel.Chip.State = o.verification.outcome == .verified ? .verified : (o.verification.outcome == .failed ? .failed : .unknown)
            if let i = model.chips.lastIndex(where: { $0.state == .running }) { model.chips[i].state = state }
            if let i = recent.firstIndex(where: { $0.state == .running }) { recent[i].state = state }
            if let r = running {
                let ok = o.result.status == .acknowledged && o.verification.outcome != .failed
                undoLabel = ok && Undo.inverse(of: r.action, detail: o.result.detail) != nil ? r.label : nil
            }
            running = nil
        case .pendingConfirmation(let c): model.pending = c?.humanLabel
        case .disambiguation(let els): badges.show(els ?? []); model.badgeCount = els?.count ?? 0
        case .cancelled(let r):
            model.statusLine = r; model.consumed = ""; model.chips = []; model.armed = nil
            badges.show([]); model.badgeCount = 0
        case .error(let m): model.statusLine = m
        case .taskScope: break   // the panel's scope outline; the notch UI has none
        case .offline(let why): model.offline = why
        case .help(let phrases): show(help: phrases)
        case .notice(let m): show(notice: m)
        case .agentCursor, .stage, .plan: break   // a stage and a plan are on the notch already (`followTask`)
        case .pointerBorrow(let b): if let b { show(notice: "Using your pointer in \(b.app): \(b.why)") }
        }
        render()
    }

    private func show(help phrases: [String]) {
        model.help = phrases
        helpClear?.cancel()
        helpClear = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled, let self else { return }
            self.model.help = nil; self.render()
        }
    }

    private var lastLoud: TimeInterval?
    private var speechEnd: TimeInterval?
    private var lastStage: String?

    // Emit only constants from this list. Dynamic steps and details never cross the log boundary.
    private func recordNotch(_ text: String, state: String, code: String) {
        guard !suspended, !closed, renderer is NotchWindow else { return }
        let fixed = ["Thinking…", "Looking…", "Checking…", "Trying a better plan", "Working",
                     "Got it", "I’m listening", "Say SpaceWalk first", "Stopped", "Stopped.", "Not checked", "Not checked.", "Done"]
        var fields: [String: JSONValue] = ["state": .string(state)]
        if let sentence = fixed.first(where: { $0 == text }) { fields["text"] = .string(sentence) }
        else { fields["code"] = .string(code) }
        if let end = RequestTimeline.current?.origin ?? speechEnd ?? lastLoud {
            fields["ms"] = .number(max(0, (Mono.now() - end) * 1000).rounded())
        }
        trace?("notch", fields)
    }

    private func recordNotice(_ text: String) {
        let failed = text.hasPrefix("Failed")
        let ignored = text == "Say SpaceWalk first"   // a hint: nothing was tried, so nothing failed
        let unchecked = text.hasPrefix("Not checked") || text.hasPrefix("Done, not checked")
        let state = failed ? "failed" : ignored ? "ignored" : unchecked ? "not_checked" : text == "Got it" ? "working" : "done"
        recordNotch(text, state: state, code: failed ? "failure_detail" : "notice")
    }

    private func show(notice text: String) {
        recordNotice(text)
        model.notice = text
        noticeClear?.cancel()
        noticeClear = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, let self else { return }
            self.model.notice = nil; self.render()
        }
    }

    private func render() {
        guard !closed, !suspended else { return }
        renderer?.render(model)
        let state: StatusIcon.State = model.offline != nil ? .offline : (!model.listening ? .paused : (model.micLoud ? .speaking : .listening))
        var tip: String = switch state {
        case .offline: "SpaceWalk: can't reach Jev (\(model.offline ?? ""))"
        case .paused: model.holdToTalk ? "SpaceWalk: hold \(hotKeyDisplay) to talk" : "SpaceWalk: paused"
        default: "SpaceWalk: \(state.rawValue)"
        }
        if let handsFree, handsFree.isOn, state == .paused { tip = "SpaceWalk: \(handsFree.line)"
        }
        let key = "\(state.rawValue)|\(tip)|\(model.live)"
        if key != statusKey {
            statusKey = key
            statusItem?.button?.image = StatusIcon.image(for: state)
            statusItem?.button?.toolTip = tip + (model.dryRun ? " (dry run)" : "") + (model.live ? " (LIVE: acts for real)" : "")
            statusItem?.length = model.live ? NSStatusItem.variableLength : NSStatusItem.squareLength
            statusItem?.button?.title = model.live ? " LIVE" : ""
            statusItem?.button?.imagePosition = model.live ? .imageLeading : .imageOnly
        }
    }

    private func buildStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = StatusIcon.image(for: .listening)
        item.button?.imagePosition = .imageOnly
        item.button?.toolTip = "SpaceWalk"
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, _ action: Selector?, tag: Int = 0, key: String = "") -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            i.target = self; i.tag = tag
            menu.addItem(i)
            return i
        }
        _ = add("Show panel", #selector(showPanel), tag: 10)
        #if AUDIO_FEED
        if !Run.testAudio { menu.addItem(WorkflowWindow.menuItem { [weak self] in self?.quit() }) }
        #else
        menu.addItem(WorkflowWindow.menuItem { [weak self] in self?.quit() })
        #endif
        _ = add("Live actions", #selector(toggleLive), tag: 13)
        _ = add("Decision model…", #selector(showDecisionSettings), tag: 11, key: ",")
        add("Switch decision model", nil, tag: 12).submenu = NSMenu()
        menu.addItem(.separator())
        _ = add("Listening (\(hotKeyDisplay))", #selector(toggleListening), tag: 1)
        _ = add("Hold \(hotKeyDisplay) to talk", #selector(toggleHold), tag: 4)
        add("Push-to-talk key", nil, tag: 9).submenu = NSMenu()
        menu.addItem(.separator())
        _ = add("What can I say?", #selector(showExamples))
        add("Recent actions", nil, tag: 6).submenu = NSMenu()
        _ = add("Undo last action", #selector(undoLast), tag: 7)
        menu.addItem(.separator())
        _ = add("Spoken feedback", #selector(toggleSpeak), tag: 2)
        _ = add("Sounds", #selector(toggleSounds), tag: 5)
        _ = add("Show overlay", #selector(toggleOverlay), tag: 3)
        _ = add("Show all speech", #selector(toggleShowAll), tag: 8)
        menu.addItem(.separator())
        _ = add("Open runs folder", #selector(openRuns))
        menu.addItem(.separator())
        _ = add("Quit SpaceWalk", #selector(quit), key: "q")
        menu.delegate = self
        item.menu = menu
        statusItem = item
    }

    @objc private func toggleListening() {
        guard !suspended else { return }
        Task { [weak self] in
            guard let self, let loop = self.loop else { return }
            // Hold-to-talk has nothing to toggle (the key is held to talk): a click shows examples.
            if loop.isHoldToTalk { await self.session?.showHelp(); return }
            if let handsFree = self.handsFree {
                handsFree.toggleMute()
                self.speaker.chime(handsFree.muted ? .paused : .listening)
                return
            }
            let paused = loop.isPaused
            await loop.setPaused(!paused)
            self.speaker.chime(paused ? .listening : .paused)
        }
    }
    @objc private func pickShortcut(_ sender: NSMenuItem) {
        guard let spec = sender.representedObject as? String,
              let chosen = PushToTalkShortcut.parse(spec) else { return }
        startupHost?.selectShortcut(chosen)
    }

    @objc private func toggleHold() {
        guard !suspended else { return }
        Task { @MainActor [weak self] in
            guard let self, let loop = self.loop else { return }
            if let handsFree = self.handsFree {
                await handsFree.setOn(!handsFree.isOn)
                UserDefaults.standard.set(!handsFree.isOn, forKey: Self.holdToTalkKey)
                self.speaker.chime(handsFree.isOn ? .listening : .paused)
                return
            }
            let on = !loop.isHoldToTalk
            if !on, !self.experimentalAlwaysListening, !(self.startupHost?.hostedDeciderReady ?? false) {
                self.show(notice: "Always-listening isn't enabled for the local model yet. Hold \(self.hotKeyDisplay) to talk, or choose a hosted model.")
                return
            }
            if !on, let startupHost = self.startupHost {
                if case .blocked = await startupHost.beginPushToTalkPress() { return }
            }
            await loop.setHoldToTalk(on)
            UserDefaults.standard.set(on, forKey: Self.holdToTalkKey)
            self.speaker.chime(on ? .paused : .listening)
        }
    }
    @objc private func showExamples() { Task { [weak self] in await self?.session?.showHelp() } }
    @objc private func undoLast() { Task { [weak self] in await self?.session?.undoLast() } }
    @objc private func toggleSpeak() { speaker.enabled.toggle() }
    @objc private func toggleSounds() { speaker.soundsEnabled.toggle() }
    @objc private func toggleOverlay() {
        #if AUDIO_FEED
        guard !Run.testAudio else { return }
        #endif
        guard let r = renderer, !suspended, handsFree?.mode != .always else { return }
        r.isVisible ? r.hide() : r.show()
    }
    @objc private func toggleShowAll() {
        showAllSpeech.toggle()
        UserDefaults.standard.set(showAllSpeech, forKey: Self.showAllSpeechKey)
        if showAllSpeech { model.engaged = true }
        render()
    }
    @objc private func openRuns() { NSWorkspace.shared.open(URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appending(path: "runs")) }
    @objc private func showPanel() { onShowPanel?() }

    /// The menu item and the panel's button. Off at every launch. Turning it on asks first, and the safe answer
    /// is the default button.
    @objc func toggleLive() {
        guard onSetLive != nil, !suspended else { return }
        let on = !model.live
        if liveByDefault { UserDefaults.standard.set(!on, forKey: Self.liveOffKey) }
        if on, !liveByDefault {   // onboarding has said all this
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Let SpaceWalk act for real?"
            alert.informativeText = "SpaceWalk will click, type and open apps on this Mac, in your real apps. It can pick the wrong step, so stay and watch.\n\n"
                + "To stop it, press Esc twice. Clicking, typing or scrolling in the app it's using pauses it; moving the mouse doesn't. It asks before steps that could do harm, and it doesn't click or type in blocked apps.\n\n"
                + "This turns off when the screen locks, the Mac sleeps or you quit SpaceWalk."
            alert.addButton(withTitle: "Keep Dry Run")
            alert.addButton(withTitle: "Turn On Live Actions")
            NSApplication.shared.activate(ignoringOtherApps: true)
            guard runLiveDialog(alert) == .alertSecondButtonReturn else { return }
        }
        applyLive(on, notice: on ? "Live actions are on. SpaceWalk acts for real." : "Live actions are off. This is a dry run again.")
    }
    private func runLiveDialog(_ alert: NSAlert) -> NSApplication.ModalResponse {
        onLiveDialog?(true)
        defer { onLiveDialog?(false) }
        return alert.runModal()
    }
    /// The screen locked, the Mac slept or the user switched. The sink refuses from this line on.
    func turnOffLive(notice: String? = nil) {
        timesAway += 1   // also stops a switch that is still turning on
        guard LiveInput.isSwitchedOn else { return }
        LiveInput.setSwitch(false)
        applyLive(false, notice: notice ?? (liveByDefault ? "SpaceWalk stopped while you were away." : "Live actions turned off while you were away. To turn them on again, use the button in the panel."))
    }
    /// At launch, after the screen is unlocked and once a lost permission is back. Never while the person is away.
    func restoreLive() {
        guard liveByDefault, !model.live, !suspended, handsFree?.isAway != true, !UserDefaults.standard.bool(forKey: Self.liveOffKey) else { return }
        applyLive(true, asked: false, notice: "SpaceWalk acts for real. Press Esc twice to stop it.")
    }
    private func applyLive(_ on: Bool, asked: Bool = true, notice: String) {
        guard let onSetLive else { return }
        let before = timesAway
        Task { [weak self] in
            let why = await onSetLive(on) { self?.timesAway == before }
            guard let self, !self.closed else { return }
            if let why {
                if !asked, self.timesAway != before { return self.show(notice: "SpaceWalk stopped while you were away.") }   // coming back tries again
                let alert = NSAlert()
                alert.messageText = "Live actions are still off"
                alert.informativeText = why
                _ = self.runLiveDialog(alert)
                return
            }
            guard on == LiveInput.isSwitchedOn else { return }   // turned off while this was waiting
            self.model.live = on; self.model.dryRun = !on
            if on { self.renderer?.show() }
            if on, asked { self.onShowPanel?() }   // coming back by itself, it opens nothing
            self.show(notice: notice)
            self.render()
        }
    }
    @objc private func showDecisionSettings() { onShowDecisionSettings?(nil) }
    @objc private func pickDecisionModel(_ sender: NSMenuItem) {
        guard let deciderName = sender.representedObject as? String,
              let choice = DecisionChoice(deciderName: deciderName) else { return }
        guard let settingsHost else {
            onShowDecisionSettings?(choice)
            return
        }
        if choice != .eos && !settingsHost.savedChoices.contains(choice) {
            onShowDecisionSettings?(choice)
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let ok = await settingsHost.apply(
                choice,
                key: nil,
                dailyCapCents: choice == .eos ? nil : settingsHost.dailyCapCents
            )
            if ok {
                self.show(notice: "Using \(choice.rawValue) for the next step.")
            } else {
                self.onShowDecisionSettings?(choice)
            }
        }
    }
    /// Before setup has finished there is nothing to save.
    @objc func quit() { if let onQuit { onQuit() } else { NSApp.terminate(nil) } }

    static func mark(_ s: OverlayModel.Chip.State) -> String {
        switch s {
        case .running: "▶"
        case .verified: "✓"
        case .unknown: "?"
        case .failed: "✗"
        }
    }

    static func ago(_ d: Date) -> String {
        let s = max(0, Int(-d.timeIntervalSinceNow))
        return s < 60 ? "\(s) s ago" : "\(s / 60) min ago"
    }
}

extension RunUI: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.item(withTag: 10)?.isHidden = onShowPanel == nil
        if let item = menu.item(withTag: 13) { item.isHidden = onSetLive == nil; item.state = model.live ? .on : .off }
        menu.item(withTag: 11)?.isEnabled = onShowDecisionSettings != nil
        if let modelItem = menu.item(withTag: 12), let modelSub = modelItem.submenu {
            let active = settingsHost?.activeChoice ?? .eos
            let saved = settingsHost?.savedChoices ?? []
            modelItem.title = "Model: \(active.rawValue)"
            modelItem.isEnabled = settingsHost != nil || onShowDecisionSettings != nil
            modelSub.removeAllItems()
            for choice in DecisionChoice.allCases {
                let suffix = if choice == .eos {
                    " (Local first)"
                } else if saved.contains(choice) {
                    " (Key saved)"
                } else {
                    " (Add key…)"
                }
                let item = NSMenuItem(
                    title: choice.rawValue + suffix,
                    action: #selector(pickDecisionModel(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = choice.deciderName
                item.state = (choice == active) ? .on : .off
                modelSub.addItem(item)
            }
        }
        let hold = model.holdToTalk
        if let l = menu.item(withTag: 1) {
            l.title = hold ? "Listening (while \(hotKeyDisplay) is held)" : "Listening (\(hotKeyDisplay))"
            l.state = model.listening && !hold ? .on : .off
            l.isEnabled = !hold
        }
        if let handsFree, let l = menu.item(withTag: 1), handsFree.isOn {
            l.title = handsFree.muted ? "Unmute (\(hotKeyDisplay))" : "Mute (\(hotKeyDisplay))"
            l.state = .off; l.isEnabled = true
        }
        if let h = menu.item(withTag: 4) { h.title = "Hold \(hotKeyDisplay) to talk"; h.state = hold ? .on : .off }
        menu.item(withTag: 2)?.state = speaker.enabled ? .on : .off
        menu.item(withTag: 5)?.state = speaker.soundsEnabled ? .on : .off
        menu.item(withTag: 3)?.isEnabled = handsFree?.mode != .always
        menu.item(withTag: 3)?.state = (renderer?.isVisible ?? false) ? .on : .off
        menu.item(withTag: 8)?.state = showAllSpeech ? .on : .off
        if let u = menu.item(withTag: 7) {
            u.title = undoLabel.map { "Undo \($0)" } ?? "Undo last action"
            u.isEnabled = undoLabel != nil
        }
        if let keySub = menu.item(withTag: 9)?.submenu {
            keySub.removeAllItems()
            let current = startupHost?.shortcut ?? .defaultShortcut
            for preset in PushToTalkShortcut.presets {
                let item = NSMenuItem(title: "\(preset.display) (\(preset.spoken))", action: #selector(pickShortcut(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = preset.spec
                item.state = (preset == current) ? .on : .off
                keySub.addItem(item)
            }
        }
        if let sub = menu.item(withTag: 6)?.submenu {
            sub.removeAllItems()
            func row(_ title: String) -> NSMenuItem { let i = NSMenuItem(title: title, action: nil, keyEquivalent: ""); i.isEnabled = false; return i }
            if recent.isEmpty { sub.addItem(row("Nothing yet")) }
            for r in recent { sub.addItem(row("\(Self.mark(r.state))  \(r.label)  ·  \(Self.ago(r.at))")) }
        }
    }
}

/// The original bottom-center pill (`--ui pill`).
@MainActor
final class PillWindow: OverlayRenderer {
    private let panel: NSPanel
    private let transcriptField = NSTextField(labelWithString: "")
    private let statusField = NSTextField(labelWithString: "")
    private let dot = NSView()

    init() {
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 720, height: 84), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = .statusBar
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        let fx = NSVisualEffectView(frame: p.contentView!.bounds)
        fx.material = .hudWindow
        fx.state = .active
        fx.blendingMode = .behindWindow
        fx.wantsLayer = true
        fx.layer?.cornerRadius = 20
        fx.layer?.masksToBounds = true
        fx.autoresizingMask = [.width, .height]
        p.contentView?.addSubview(fx)
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 6
        dot.translatesAutoresizingMaskIntoConstraints = false
        transcriptField.translatesAutoresizingMaskIntoConstraints = false
        transcriptField.lineBreakMode = .byTruncatingHead
        transcriptField.maximumNumberOfLines = 2
        statusField.translatesAutoresizingMaskIntoConstraints = false
        statusField.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        statusField.textColor = .secondaryLabelColor
        statusField.lineBreakMode = .byTruncatingTail
        fx.addSubview(dot); fx.addSubview(transcriptField); fx.addSubview(statusField)
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 12), dot.heightAnchor.constraint(equalToConstant: 12),
            dot.leadingAnchor.constraint(equalTo: fx.leadingAnchor, constant: 18),
            dot.centerYAnchor.constraint(equalTo: transcriptField.centerYAnchor),
            transcriptField.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 12),
            transcriptField.trailingAnchor.constraint(equalTo: fx.trailingAnchor, constant: -18),
            transcriptField.topAnchor.constraint(equalTo: fx.topAnchor, constant: 14),
            statusField.leadingAnchor.constraint(equalTo: transcriptField.leadingAnchor),
            statusField.trailingAnchor.constraint(equalTo: transcriptField.trailingAnchor),
            statusField.topAnchor.constraint(equalTo: transcriptField.bottomAnchor, constant: 6),
            statusField.bottomAnchor.constraint(equalTo: fx.bottomAnchor, constant: -12),
        ])
        panel = p
        layout()
    }

    var isVisible: Bool { panel.isVisible }
    func show() { panel.orderFrontRegardless() }
    func hide() { panel.orderOut(nil) }
    var debugPanel: NSPanel { panel }

    func render(_ m: OverlayModel) {
        transcriptField.attributedStringValue = OverlayText.transcript(m, size: 20, bright: .labelColor, dim: .tertiaryLabelColor)
        if let help = m.help, m.rawText.isEmpty { transcriptField.attributedStringValue = OverlayText.help(help, size: 18, bright: .labelColor, dim: .tertiaryLabelColor) }
        var s = OverlayText.compactEvidence(m.notice ?? m.statusLine)
        if let armed = m.armed { s = "⋯ \(armed)  (when you stop talking)" }
        if let why = m.offline { s = "can't reach Jev · \(why)" }
        if let pending = m.pending { s = "confirm? \(pending)   (say \"confirm\" or \"cancel\")" }
        if m.badgeCount > 0 { s = "which one? say a number, 1 to \(m.badgeCount)" }
        if m.dryRun { s = "[dry run] " + s }
        if m.live { s = "LIVE  ·  " + s }
        statusField.stringValue = s
        dot.layer?.backgroundColor = OverlayText.dotColor(m).cgColor
        layout()
    }

    private func layout() {
        guard let screen = NSScreen.main else { return }
        let width: CGFloat = min(760, screen.visibleFrame.width - 80)
        panel.contentView?.layoutSubtreeIfNeeded()
        let height = max(72, (panel.contentView?.fittingSize.height ?? 84))
        panel.setFrame(NSRect(x: screen.visibleFrame.midX - width / 2, y: screen.visibleFrame.minY + 48, width: width, height: height), display: true)
    }
}

enum OverlayText {
    @MainActor
    static func transcript(_ m: OverlayModel, size: CGFloat, bright: NSColor, dim: NSColor) -> NSAttributedString {
        let text = NSMutableAttributedString()
        let dimA: [NSAttributedString.Key: Any] = [.foregroundColor: dim, .font: NSFont.systemFont(ofSize: size, weight: .medium)]
        let brightA: [NSAttributedString.Key: Any] = [.foregroundColor: bright, .font: NSFont.systemFont(ofSize: size, weight: .medium)]
        if !m.consumed.isEmpty, let range = m.rawText.range(of: m.consumed, options: [.caseInsensitive, .anchored]) {
            text.append(NSAttributedString(string: String(m.rawText[..<range.upperBound]), attributes: dimA))
            text.append(NSAttributedString(string: String(m.rawText[range.upperBound...]), attributes: brightA))
        } else {
            let placeholder = m.listening ? "Listening…" : (m.holdToTalk ? "Hold \(m.hotKey) to talk" : "Paused")
            text.append(NSAttributedString(string: m.rawText.isEmpty ? placeholder : m.rawText, attributes: m.rawText.isEmpty ? dimA : brightA))
        }
        return text
    }

    /// "Try “scroll down” · “go back” · …": the answer to "what can I say?".
    @MainActor
    static func help(_ phrases: [String], size: CGFloat, bright: NSColor, dim: NSColor) -> NSAttributedString {
        let text = NSMutableAttributedString(string: "Try  ", attributes: [.foregroundColor: dim, .font: NSFont.systemFont(ofSize: size, weight: .medium)])
        text.append(NSAttributedString(string: phrases.map { "“\($0)”" }.joined(separator: "  ·  "),
                                       attributes: [.foregroundColor: bright, .font: NSFont.systemFont(ofSize: size, weight: .medium)]))
        return text
    }

    /// Evidence for the overlay: a URL becomes its host and the start of its path
    /// ("en.wikipedia.org/w/…"); the full string stays in the run log.
    static func compactEvidence(_ s: String) -> String {
        guard let re = try? NSRegularExpression(pattern: #"https?://[^\s'"]+"#) else { return s }
        var out = s
        for m in re.matches(in: s, range: NSRange(s.startIndex..., in: s)).reversed() {
            guard let r = Range(m.range, in: s) else { continue }
            let raw = String(s[r])
            let short: String = {
                guard let u = URL(string: raw), let host = u.host else { return String(raw.prefix(40)) + "…" }
                let h = host.replacingOccurrences(of: "www.", with: "")
                let path = u.path
                guard path.count > 1 else { return h }
                let first = path.split(separator: "/").first.map(String.init) ?? ""
                return h + "/" + first + (path.split(separator: "/").count > 1 || u.query != nil ? "/…" : "")
            }()
            out.replaceSubrange(Range(m.range, in: out)!, with: short)
        }
        return out
    }

    /// Orange while Jev is unreachable, yellow while paused, dim white between holds, green while
    /// listening (bright while the mic is loud, so the folded notch still shows it hears you).
    static func dotColor(_ m: OverlayModel) -> NSColor {
        if m.offline != nil { return .systemOrange }
        if m.paused { return .systemYellow }
        if !m.listening { return NSColor.white.withAlphaComponent(0.55) }
        return m.micLoud ? .systemGreen : NSColor.systemGreen.withAlphaComponent(0.7)
    }
}

/// Numbered badges at element frames while a `disambiguate` decision waits for a spoken number
/// (plan Phase 4). AX frames use a top-left origin on the primary display; AppKit uses bottom-left.
@MainActor
final class BadgeOverlay {
    private var panels: [NSPanel] = []

    func show(_ elements: [Element]) {
        panels.forEach { $0.orderOut(nil) }
        panels = []
        guard !elements.isEmpty, let primary = NSScreen.screens.first else { return }
        let screenHeight = primary.frame.height
        for (i, e) in elements.prefix(9).enumerated() {
            let size: CGFloat = 26
            let x = CGFloat(e.frame.x) - 4
            let y = screenHeight - CGFloat(e.frame.y) - size + 4
            let p = NSPanel(contentRect: NSRect(x: x, y: y, width: size, height: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.level = .statusBar
            p.isOpaque = false
            p.backgroundColor = .clear
            p.ignoresMouseEvents = true
            p.hasShadow = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            let v = NSView(frame: NSRect(x: 0, y: 0, width: size, height: size))
            v.wantsLayer = true
            v.layer?.backgroundColor = NSColor.systemOrange.cgColor
            v.layer?.cornerRadius = size / 2
            v.layer?.borderColor = NSColor.white.cgColor
            v.layer?.borderWidth = 2
            let label = NSTextField(labelWithString: "\(i + 1)")
            label.font = .systemFont(ofSize: 14, weight: .bold)
            label.textColor = .white
            label.alignment = .center
            label.frame = NSRect(x: 0, y: 3, width: size, height: 18)
            v.addSubview(label)
            p.contentView = v
            p.orderFrontRegardless()
            panels.append(p)
        }
    }
}


/// Menu-bar icon: an SF Symbol rendered as a template image, so it follows the menu bar's light
/// or dark appearance. Listening = a microphone; speaking = a waveform (the mic is above the
/// loud threshold); paused = a crossed microphone; offline = the network warning.
enum StatusIcon {
    enum State: String { case listening, speaking, paused, offline }

    @MainActor
    static func image(for state: State) -> NSImage? {
        let name: String
        switch state {
        case .listening: name = "mic"
        case .speaking: name = "waveform"
        case .paused: name = "mic.slash"
        case .offline: name = "wifi.exclamationmark"
        }
        let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        guard let img = (NSImage(systemSymbolName: name, accessibilityDescription: "SpaceWalk \(state.rawValue)")
                         ?? NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: "SpaceWalk \(state.rawValue)"))?.withSymbolConfiguration(config) else { return nil }
        img.isTemplate = true
        return img
    }
}

/// Floating startup window presenting Darrell's `LocalModelStartup(state:model:error:setup:retry:content:)`
/// on the main actor while local Eos prepares (or awaits setup / retry) and no valid hosted decider
/// is selected. Automatically hides once `host.canOpenPushToTalk` becomes `true`.
@MainActor
final class StartupOverlayWindow {
    private let host: LocalModelStartupHost
    private let panel: NSPanel
    private var closed = false

    init(host: LocalModelStartupHost, onOpenDecisionSettings: (() -> Void)? = nil) {
        self.host = host
        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 470, height: 120),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.level = .floating
        p.isFloatingPanel = true
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.becomesKeyOnlyIfNeeded = true
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.contentView = NSHostingView(
            rootView: LocalModelStartupView(
                host: host,
                onOpenDecisionSettings: onOpenDecisionSettings
            ) { EmptyView() }
        )
        p.center()
        self.panel = p
        observeVisibility()
    }

    private func observeVisibility() {
        guard !closed else { return }
        let shouldHide = withObservationTracking {
            host.canOpenPushToTalk && host.shortcutClash == nil
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeVisibility() }
        }
        if shouldHide {
            panel.orderOut(nil)
        } else {
            panel.orderFrontRegardless()
        }
    }

    func close() {
        closed = true
        panel.orderOut(nil)
    }
}
