import Foundation
import Observation
import SwiftUI
import class JevCore.SwappableDecider
import enum JevCore.DeciderBackendID
import enum JevCore.LocalModelPreparationState
import protocol JevCore.CredentialStoring
import struct JevCore.LocalModelPreparationUpdate

/// Seam over local model installation and preparation (`FluidUseDecision2Backend` in the app,
/// deterministic fakes in tests so tests never download weights, load Core ML, or open a mic).
public protocol LocalModelPreparing: Sendable {
    var model: Decision2Model { get }
    /// True when the local model snapshot is present on disk (no network I/O).
    func isInstalled() async -> Bool
    /// Runs explicit user-initiated setup (never called automatically at launch).
    func install() async throws
    /// Compiles (if needed), loads, and warms the local model, reporting progress updates.
    func prepare(onStateChange: (@Sendable (LocalModelPreparationUpdate) -> Void)?) async throws
}

extension LocalModelPreparing {
    public var model: Decision2Model { .eos }
}

@available(macOS 15.0, *)
extension FluidUseDecision2Backend: LocalModelPreparing {
    public func isInstalled() async -> Bool {
        installedSnapshotDirectory() != nil
    }

    public func install() async throws {
        _ = try await Self.ensureWeightsDownloaded(model: model, modelsRootDirectory: modelsRootDirectory)
    }
}

/// Result of checking the global push-to-talk shortcut against model readiness.
public enum PushToTalkPressOutcome: Sendable, Equatable {
    case allowed
    case blocked(sentence: String)
}

/// Live push-to-talk hold state forwarded from `VoiceLoop` so `AgentPanel` visibly switches to
/// `Listening` (waveform + live transcript + "Release to finish") while the shortcut is held.
public struct ActiveVoiceHoldStatus: Sendable, Equatable {
    public var transcript: String
    public var level: Float

    public init(transcript: String, level: Float) {
        self.transcript = transcript
        self.level = level
    }
}

/// Main-actor coordinator binding local Eos preparation (`backend.prepare`), the configurable
/// push-to-talk shortcut (`PushToTalkShortcut`), macOS system-shortcut clash detection, Darrell's
/// `LocalModelStartup(state:model:error:shortcut:setup:retry:content:)`, and the global
/// push-to-talk microphone gate (`state.allowsLocalPushToTalk`).
///
/// Rules enforced:
/// - Single source of truth for the push-to-talk key (`shortcut`, defaulting to non-clashing `⌃⇧Space`),
///   checked at launch against enabled macOS system shortcuts with a plain sentence and live picker.
/// - Installed launch calls `backend.prepare` automatically; uninstalled launch stays `.notInstalled`.
/// - `setup()` installs weights on explicit user action and immediately runs `backend.prepare`.
/// - `retry()` re-runs `backend.prepare`.
/// - Every `update.state` from `backend.prepare` is delivered in order on `@MainActor`.
/// - Push-to-talk checks `state.allowsLocalPushToTalk` (only `.ready` passes) before opening the
///   microphone; while not ready, pressing gives a plain sentence and never opens the mic.
/// - When a hosted decider (`jev`, `gpt-6-luna`, `gemini-decision-2`) is selected and valid,
///   neither the UI nor push-to-talk waits for local Eos.
@Observable @MainActor
public final class LocalModelStartupHost {
    public private(set) var state: LocalModelPreparationState = .notInstalled
    public private(set) var lastError: (any Error)?
    public private(set) var hostedDeciderReady: Bool = false
    public private(set) var isMicrophoneOpen: Bool = false
    public private(set) var lastNotice: String?
    public private(set) var shortcut: PushToTalkShortcut
    public private(set) var shortcutClash: PushToTalkShortcutClash?
    public private(set) var activeVoiceHold: ActiveVoiceHoldStatus?
    /// Ordered history of states delivered on `@MainActor` (for diagnostics and deterministic tests).
    public private(set) var stateHistory: [LocalModelPreparationState] = []

    /// Current preparation or setup task so tests and callers can await completion deterministically.
    @ObservationIgnored public private(set) var activeTask: Task<Void, Never>?
    @ObservationIgnored private var preparing = false
    @ObservationIgnored private var registrationConflict = false

    private let backend: any LocalModelPreparing
    private let isHostedActiveAndValid: @Sendable () async -> Bool
    private let openMicrophone: @MainActor () async throws -> Void
    private let onNotice: @MainActor (String) -> Void
    private let shortcutStore: any PushToTalkShortcutStoring
    private let readSystemShortcuts: @MainActor () -> [SystemShortcutEntry]
    /// Re-registers the global shortcut live and returns `true` if the OS reports a hot-key conflict.
    private let onShortcutChanged: @MainActor (PushToTalkShortcut) -> Bool

    public init(
        backend: any LocalModelPreparing,
        initialShortcut: PushToTalkShortcut? = nil,
        shortcutStore: any PushToTalkShortcutStoring = InMemoryPushToTalkShortcutStore(),
        readSystemShortcuts: @escaping @MainActor () -> [SystemShortcutEntry] = {
            SystemShortcutClashDetector.readEnabledSystemShortcuts()
        },
        onShortcutChanged: @escaping @MainActor (PushToTalkShortcut) -> Bool = { _ in false },
        isHostedActiveAndValid: @escaping @Sendable () async -> Bool = { false },
        openMicrophone: @escaping @MainActor () async throws -> Void = {},
        onNotice: @escaping @MainActor (String) -> Void = { _ in }
    ) {
        self.backend = backend
        self.shortcutStore = shortcutStore
        self.shortcut = initialShortcut ?? shortcutStore.loadShortcut() ?? .defaultShortcut
        self.readSystemShortcuts = readSystemShortcuts
        self.onShortcutChanged = onShortcutChanged
        self.isHostedActiveAndValid = isHostedActiveAndValid
        self.openMicrophone = openMicrophone
        self.onNotice = onNotice
    }

    public convenience init(
        backend: any LocalModelPreparing,
        swappableDecider: SwappableDecider,
        credentials: any CredentialStoring,
        initialShortcut: PushToTalkShortcut? = nil,
        shortcutStore: any PushToTalkShortcutStoring = UserDefaultsPushToTalkShortcutStore(),
        readSystemShortcuts: @escaping @MainActor () -> [SystemShortcutEntry] = {
            SystemShortcutClashDetector.readEnabledSystemShortcuts()
        },
        onShortcutChanged: @escaping @MainActor (PushToTalkShortcut) -> Bool = { _ in false },
        openMicrophone: @escaping @MainActor () async throws -> Void = {},
        onNotice: @escaping @MainActor (String) -> Void = { _ in }
    ) {
        self.init(
            backend: backend,
            initialShortcut: initialShortcut,
            shortcutStore: shortcutStore,
            readSystemShortcuts: readSystemShortcuts,
            onShortcutChanged: onShortcutChanged,
            isHostedActiveAndValid: {
                let active = await swappableDecider.activeBackend
                guard active.isHosted else { return false }
                return await credentials.hasKey(for: active)
            },
            openMicrophone: openMicrophone,
            onNotice: onNotice
        )
    }

    /// Selected local model variant (`eos` 1.4 GB default or `kai` 1.1 GB) forwarded to Darrell's view.
    public var model: Decision2Model { backend.model }

    /// True when push-to-talk may open the microphone right now (either a valid hosted decider is
    /// selected, or local Eos `state.allowsLocalPushToTalk` is true, i.e. `.ready`).
    public var canOpenPushToTalk: Bool {
        hostedDeciderReady || state.allowsLocalPushToTalk
    }

    /// Non-clashing alternative shortcuts available to pick right now.
    public var availableShortcutAlternatives: [PushToTalkShortcut] {
        SystemShortcutClashDetector.nonClashingAlternatives(
            excluding: shortcut,
            enabledShortcuts: readSystemShortcuts()
        )
    }

    /// Updates the live hold-to-talk indicator shown on `AgentPanel` while the user holds the shortcut.
    public func updateVoiceHold(listening: Bool, transcript: String, level: Float) {
        if listening {
            activeVoiceHold = ActiveVoiceHoldStatus(transcript: transcript, level: level)
        } else if activeVoiceHold != nil {
            activeVoiceHold = nil
        }
    }

    /// Surfaces a plain user-facing explanation (e.g. missing permission or Secure Keyboard Entry)
    /// visibly on both the startup card and any open panel/overlay.
    public func postNotice(_ sentence: String) {
        lastNotice = sentence
        onNotice(sentence)
    }

    /// Records whether Carbon hot-key registration reported an existing binding conflict at install.
    public func noteRegistrationConflict(_ conflicted: Bool) {
        registrationConflict = conflicted
        evaluateShortcutClash(announce: conflicted)
    }

    /// Switches the push-to-talk shortcut live (no restart), saves it, re-registers the hot key,
    /// and re-checks for system shortcut clashes.
    public func selectShortcut(_ newShortcut: PushToTalkShortcut) {
        shortcut = newShortcut
        shortcutStore.saveShortcut(newShortcut)
        registrationConflict = onShortcutChanged(newShortcut)
        evaluateShortcutClash(announce: true)
    }

    /// Non-blocking entry point for app launch: checks shortcut clashes and prepares Eos if installed.
    public func startAtLaunch() {
        guard !preparing else { return }
        activeTask = Task { @MainActor [weak self] in
            await self?.launch()
        }
    }

    /// Runs the launch sequence: detects enabled macOS shortcut clashes, refreshes hosted selection,
    /// and prepares local Eos if installed. Never downloads weights automatically when uninstalled.
    public func launch() async {
        evaluateShortcutClash(announce: true)
        hostedDeciderReady = await isHostedActiveAndValid()
        guard await backend.isInstalled() else {
            state = .notInstalled
            lastError = nil
            return
        }
        await runPrepare()
    }

    /// Re-evaluates whether a hosted decider is currently active and has a valid saved credential.
    public func refreshDeciderSelection() async {
        hostedDeciderReady = await isHostedActiveAndValid()
        if hostedDeciderReady, shortcutClash == nil {
            lastNotice = nil
        }
    }

    /// Action bound to Darrell's `LocalModelStartup` "Set up" button.
    public func setup() {
        guard !preparing else { return }
        activeTask = Task { @MainActor [weak self] in
            await self?.performSetup()
        }
    }

    /// Installs local weights on explicit user request, then immediately runs `backend.prepare`.
    public func performSetup() async {
        guard !preparing else { return }
        preparing = true
        lastError = nil
        do {
            try await backend.install()
        } catch {
            lastError = error
            state = .failed
            stateHistory.append(.failed)
            preparing = false
            return
        }
        preparing = false
        await runPrepare()
    }

    /// Action bound to Darrell's `LocalModelStartup` "Try again" button.
    public func retry() {
        guard !preparing else { return }
        activeTask = Task { @MainActor [weak self] in
            await self?.performRetry()
        }
    }

    /// Re-runs `backend.prepare` and delivers every `update.state` on `@MainActor`.
    public func performRetry() async {
        await runPrepare()
    }

    /// Evaluates a global push-to-talk shortcut press before touching the microphone.
    ///
    /// - If a hosted decider is selected and valid, or `state.allowsLocalPushToTalk` (`.ready`),
    ///   lazily opens the microphone once and returns `.allowed`.
    /// - Otherwise, emits a plain user-facing sentence and returns `.blocked` without opening the mic.
    @discardableResult
    public func beginPushToTalkPress() async -> PushToTalkPressOutcome {
        hostedDeciderReady = await isHostedActiveAndValid()

        if !hostedDeciderReady {
            guard state.allowsLocalPushToTalk else {
                let sentence = Self.blockedPushToTalkSentence(for: state)
                lastNotice = sentence
                onNotice(sentence)
                return .blocked(sentence: sentence)
            }
        }

        if !isMicrophoneOpen {
            do {
                try await openMicrophone()
                isMicrophoneOpen = true
            } catch let permError as PushToTalkPermissionError {
                let sentence = permError.sentence
                lastNotice = sentence
                onNotice(sentence)
                return .blocked(sentence: sentence)
            } catch {
                let sentence = "Turn on Microphone and Speech Recognition for SpaceWalk in System Settings to use push-to-talk."
                lastNotice = sentence
                onNotice(sentence)
                return .blocked(sentence: sentence)
            }
        }

        if shortcutClash == nil {
            lastNotice = nil
        }
        return .allowed
    }

    /// Plain, non-technical sentence shown when the user presses push-to-talk before Eos is ready.
    public static func blockedPushToTalkSentence(for state: LocalModelPreparationState) -> String {
        switch state {
        case .notInstalled:
            return "Set up the local model before using push-to-talk."
        case .compilingModel, .loading, .warmingUp:
            return "The local model is still preparing. Try push-to-talk again in a moment."
        case .failed:
            return "The local model isn't ready. Try again, or choose a hosted model in Settings."
        case .ready:
            return ""
        }
    }

    // MARK: - Internal helpers

    private func evaluateShortcutClash(announce: Bool) {
        let enabled = readSystemShortcuts()
        let clash = SystemShortcutClashDetector.detectClash(
            for: shortcut,
            enabledShortcuts: enabled,
            registrationConflict: registrationConflict
        )
        shortcutClash = clash
        if let clash {
            lastNotice = clash.sentence
            if announce {
                onNotice(clash.sentence)
            }
        } else if lastNotice != nil {
            lastNotice = nil
        }
    }

    private func runPrepare() async {
        guard !preparing else { return }
        preparing = true
        defer { preparing = false }
        lastError = nil

        let (stream, continuation) = AsyncStream<LocalModelPreparationUpdate>.makeStream()
        let backend = self.backend
        let worker = Task.detached { () throws -> Void in
            defer { continuation.finish() }
            try await backend.prepare { update in
                continuation.yield(update)
            }
        }

        for await update in stream {
            if Task.isCancelled {
                worker.cancel()
                return
            }
            apply(update)
        }

        do {
            try await worker.value
        } catch {
            if state != .notInstalled {
                lastError = error
                if state != .failed {
                    state = .failed
                    stateHistory.append(.failed)
                }
            }
        }
    }

    private func apply(_ update: LocalModelPreparationUpdate) {
        MainActor.assertIsolated()
        state = update.state
        stateHistory.append(update.state)
        if update.state == .ready {
            lastError = nil
            if shortcutClash == nil {
                lastNotice = nil
            }
        }
    }
}

/// Banner shown when the configured push-to-talk key clashes with an enabled macOS shortcut,
/// offering one-click non-clashing replacements.
@MainActor
public struct ShortcutClashBanner: View {
    let clash: PushToTalkShortcutClash
    let onSelect: (PushToTalkShortcut) -> Void

    public init(clash: PushToTalkShortcutClash, onSelect: @escaping (PushToTalkShortcut) -> Void) {
        self.clash = clash
        self.onSelect = onSelect
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Push-to-talk shortcut conflict", systemImage: "keyboard.badge.exclamationmark")
                .font(.subheadline.bold())
            Text(clash.sentence)
                .fixedSize(horizontal: false, vertical: true)
            if !clash.alternatives.isEmpty {
                HStack(spacing: 8) {
                    ForEach(clash.alternatives, id: \.spec) { option in
                        Button("Use \(option.display)") {
                            onSelect(option)
                        }
                        .accessibilityLabel("Use \(option.spoken) for push-to-talk")
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 470, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color.orange.opacity(0.6)))
    }
}

/// Main-actor SwiftUI binding from `LocalModelStartupHost` to Darrell's
/// `LocalModelStartup(state:model:error:shortcut:setup:retry:content:)` plus any active
/// system-shortcut clash picker.
///
/// Keep `@State var draft` outside this view, and pass `isTaskActive: true` while a task is
/// active so `Stop` is never replaced mid-task. When a hosted decider is selected and valid,
/// `content()` renders immediately without waiting for Eos.
@MainActor
public struct LocalModelStartupView<Content: View>: View {
    let host: LocalModelStartupHost
    let isTaskActive: Bool
    let onOpenDecisionSettings: (() -> Void)?
    let content: () -> Content

    public init(
        host: LocalModelStartupHost,
        isTaskActive: Bool = false,
        onOpenDecisionSettings: (() -> Void)? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.host = host
        self.isTaskActive = isTaskActive
        self.onOpenDecisionSettings = onOpenDecisionSettings
        self.content = content
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !isTaskActive, let clash = host.shortcutClash {
                ShortcutClashBanner(clash: clash) { chosen in
                    host.selectShortcut(chosen)
                }
            }
            if !isTaskActive, !host.hostedDeciderReady,
               let notice = host.lastNotice,
               !notice.isEmpty,
               notice != host.shortcutClash?.sentence {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.circle")
                        .accessibilityHidden(true)
                    Text(notice)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if let onOpenDecisionSettings {
                        Button("Decision model…", action: onOpenDecisionSettings)
                    }
                }
                .padding(12)
                .frame(width: 470, alignment: .leading)
                .background(.background, in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.orange.opacity(0.6)))
            }
            if host.hostedDeciderReady || isTaskActive {
                content()
            } else {
                LocalModelStartup(
                    state: host.state,
                    model: host.model,
                    error: host.lastError,
                    shortcut: host.shortcut,
                    setup: { host.setup() },
                    retry: { host.retry() },
                    content: content
                )
                if !host.state.allowsLocalPushToTalk, let onOpenDecisionSettings {
                    HStack {
                        Text("Have an API key for Jev, gpt-6-luna, or Gemini?")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Decision model…", action: onOpenDecisionSettings)
                            .font(.callout)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .frame(width: 470, alignment: .leading)
                    .background(.background, in: RoundedRectangle(cornerRadius: 14))
                    .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.secondary.opacity(0.3)))
                }
            }
        }
    }
}
