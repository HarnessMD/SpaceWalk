import AppKit
import Foundation
import Observation
import os
import SwiftUI
import class JevCore.HostedCostTracker
import class JevCore.SwappableDecider
import enum JevCore.DeciderBackendID
import protocol JevCore.CredentialStoring

extension DecisionChoice {
    public var backendID: DeciderBackendID {
        switch self {
        case .eos: .eos
        case .jev: .jev
        case .luna: .gpt6Luna
        case .gemini: .geminiDecision2
        }
    }

    public init(backendID: DeciderBackendID) {
        switch backendID {
        case .eos: self = .eos
        case .jev: self = .jev
        case .gpt6Luna: self = .luna
        case .geminiDecision2: self = .gemini
        }
    }

    public var panelModel: PanelModel {
        switch self {
        case .eos: .local
        case .jev: .jev
        case .luna: .luna
        case .gemini: .gemini
        }
    }
}

// MARK: - Persisted model choice across launches (non-secret; keys live in Keychain only)

public struct SavedDecisionPreference: Sendable, Equatable {
    public var choice: DecisionChoice
    public var dailyCapCents: Int?

    public init(choice: DecisionChoice, dailyCapCents: Int? = nil) {
        self.choice = choice
        self.dailyCapCents = dailyCapCents
    }
}

public protocol DecisionPreferenceStoring: Sendable {
    func loadPreference() -> SavedDecisionPreference?
    func savePreference(_ preference: SavedDecisionPreference)
}

public struct UserDefaultsDecisionPreferenceStore: DecisionPreferenceStoring {
    public static let choiceKey = "selectedDecisionModel"
    public static let dailyCapKey = "hostedDecisionDailyCapCents"
    /// The default was $0.50 until December 2026, and it was saved along with the model, so a saved 50 is most
    /// likely that default and not a choice. It is raised once; a 50 chosen after that stays.
    static let oldDefaultCapCents = 50
    private var capRaisedKey: String { capDefaultsKey + ".oldDefaultRaised" }

    public let choiceDefaultsKey: String
    public let capDefaultsKey: String

    public init(
        choiceDefaultsKey: String = Self.choiceKey,
        capDefaultsKey: String = Self.dailyCapKey
    ) {
        self.choiceDefaultsKey = choiceDefaultsKey
        self.capDefaultsKey = capDefaultsKey
    }

    /// Run before either settings host reads its preference. Later explicit choices win.
    public static func migrateVoiceDefaultsOnce(_ defaults: UserDefaults = .standard) {
        let flag = "voiceDefaultsMigratedV1"
        guard !defaults.bool(forKey: flag) else { return }
        if defaults.string(forKey: PushToTalkShortcut.defaultsKey) == "ctrl+shift+space" {
            defaults.set(PushToTalkShortcut.defaultSpec, forKey: PushToTalkShortcut.defaultsKey)
        }
        if defaults.string(forKey: choiceKey) == "jev" {
            defaults.set(DecisionChoice.luna.deciderName, forKey: choiceKey)
        }
        defaults.set(true, forKey: flag)
    }

    public func loadPreference() -> SavedDecisionPreference? {
        raiseOldDefaultOnce()
        guard let rawChoice = UserDefaults.standard.string(forKey: choiceDefaultsKey),
              let choice = DecisionChoice(deciderName: rawChoice) else {
            return nil
        }
        let rawCap = UserDefaults.standard.object(forKey: capDefaultsKey) as? Int
        let validCap = (rawCap ?? 0) > 0 ? rawCap : nil
        return SavedDecisionPreference(choice: choice, dailyCapCents: validCap)
    }

    private func raiseOldDefaultOnce() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: capRaisedKey) else { return }
        if defaults.object(forKey: capDefaultsKey) as? Int == Self.oldDefaultCapCents {
            defaults.set(HostedCostTracker.defaultDailyCapCents, forKey: capDefaultsKey)
        }
        defaults.set(true, forKey: capRaisedKey)
    }

    public func savePreference(_ preference: SavedDecisionPreference) {
        UserDefaults.standard.set(preference.choice.deciderName, forKey: choiceDefaultsKey)
        if let cap = preference.dailyCapCents, cap > 0 {
            UserDefaults.standard.set(cap, forKey: capDefaultsKey)
        }
    }
}

public final class InMemoryDecisionPreferenceStore: DecisionPreferenceStoring, Sendable {
    private let state: OSAllocatedUnfairLock<SavedDecisionPreference?>

    public init(initial: SavedDecisionPreference? = nil) {
        self.state = OSAllocatedUnfairLock(initialState: initial)
    }

    public func loadPreference() -> SavedDecisionPreference? {
        state.withLock { $0 }
    }

    public func savePreference(_ preference: SavedDecisionPreference) {
        state.withLock { $0 = preference }
    }
}

/// Main-actor coordinator binding Darrell's `DecisionSettings` view and the menu bar's model
/// switcher to `SwappableDecider`, `CredentialStoring` (`KeychainCredentialStore`), and
/// `DecisionPreferenceStoring`.
///
/// Privacy & safety invariants:
/// - Local Eos (`eos-0.8b`) is always the default when the user has not explicitly selected a
///   hosted model, even if Keychain holds saved keys.
/// - Once the user explicitly selects and validates a hosted model (`Jev`, `gpt-6-luna`, or
///   `Gemini Decision 2`), the non-secret model ID + daily cap are persisted in
///   `DecisionPreferenceStoring` so relaunching calls `SwappableDecider.switchToHosted` with the
///   Keychain key automatically.
/// - Keys are never retained in properties on this host, never written to `UserDefaults` or logs,
///   and never read back onto screen (`refresh()` checks `credentials.hasKey(for:)` attributes only).
@Observable @MainActor
public final class DecisionSettingsHost: DecisionSettingsCommands {
    public private(set) var activeChoice: DecisionChoice = .eos
    public private(set) var savedChoices: Set<DecisionChoice> = []
    public private(set) var dailyCapCents: Int = HostedCostTracker.defaultDailyCapCents
    public private(set) var fallbackNotice: String?

    public var panelModel: PanelModel {
        activeChoice.panelModel
    }

    private let swappableDecider: SwappableDecider
    private let credentials: any CredentialStoring
    private let preferenceStore: any DecisionPreferenceStoring
    private let onSelectionChanged: @MainActor () async -> Void

    public init(
        swappableDecider: SwappableDecider,
        credentials: any CredentialStoring,
        preferenceStore: any DecisionPreferenceStoring = InMemoryDecisionPreferenceStore(),
        onSelectionChanged: @escaping @MainActor () async -> Void = {}
    ) {
        self.swappableDecider = swappableDecider
        self.credentials = credentials
        self.preferenceStore = preferenceStore
        self.onSelectionChanged = onSelectionChanged
    }

    /// Restores any previously chosen hosted model at app launch by calling
    /// `SwappableDecider.switchToHosted(..., newKey: nil)` against `CredentialStoring`.
    /// When no preference was saved (or `.eos` was selected, or the Keychain key was removed),
    /// Eos 0.8B remains the active default.
    public func restoreAtLaunch() async {
        if let savedPref = preferenceStore.loadPreference() {
            if let cap = savedPref.dailyCapCents, cap > 0 {
                await swappableDecider.costTracker.setDailyCapCents(cap)
            }
            if savedPref.choice != .eos,
               await credentials.hasKey(for: savedPref.choice.backendID) {
                let activated = await swappableDecider.switchToHosted(
                    savedPref.choice.backendID,
                    newKey: nil,
                    dailyCapCents: savedPref.dailyCapCents
                )
                if !activated {
                    preferenceStore.savePreference(
                        SavedDecisionPreference(choice: .eos, dailyCapCents: savedPref.dailyCapCents)
                    )
                }
            } else if savedPref.choice != .eos {
                preferenceStore.savePreference(
                    SavedDecisionPreference(choice: .eos, dailyCapCents: savedPref.dailyCapCents)
                )
            }
        }
        await refresh()
        await onSelectionChanged()
    }

    /// Synchronizes observable state from `SwappableDecider` and `CredentialStoring` without
    /// loading or exposing raw credential strings.
    public func refresh() async {
        let activeBackend = await swappableDecider.activeBackend
        let costSnap = await swappableDecider.costTracker.snapshot()
        let fallback = await swappableDecider.lastFallbackNotice

        var saved: Set<DecisionChoice> = []
        for choice in [DecisionChoice.jev, .luna, .gemini] {
            if await credentials.hasKey(for: choice.backendID) {
                saved.insert(choice)
            }
        }

        activeChoice = DecisionChoice(backendID: activeBackend)
        dailyCapCents = max(1, costSnap.dailyCapCents)
        fallbackNotice = fallback
        savedChoices = saved
    }

    /// Lightweight update after a panel step so any hosted-to-Eos fallback banner appears promptly.
    public func syncFallbackNotice() async {
        fallbackNotice = await swappableDecider.lastFallbackNotice
    }

    public func test(_ choice: DecisionChoice, key: String) async -> Bool {
        guard choice != .eos else { return false }
        return await swappableDecider.testKey(key, for: choice.backendID)
    }

    public func apply(_ choice: DecisionChoice, key: String?, dailyCapCents: Int?) async -> Bool {
        if choice == .eos {
            await swappableDecider.useLocal()
            await refresh()
            preferenceStore.savePreference(
                SavedDecisionPreference(choice: .eos, dailyCapCents: self.dailyCapCents)
            )
            await onSelectionChanged()
            return true
        }

        let switched = await swappableDecider.switchToHosted(
            choice.backendID,
            newKey: key,
            dailyCapCents: dailyCapCents
        )
        await refresh()
        if switched {
            preferenceStore.savePreference(
                SavedDecisionPreference(choice: choice, dailyCapCents: self.dailyCapCents)
            )
            await onSelectionChanged()
        }
        return switched
    }

    public func removeKey(_ choice: DecisionChoice) async -> Bool {
        guard choice != .eos else { return false }
        let removed = await swappableDecider.removeKey(choice.backendID)
        await refresh()
        if removed {
            if preferenceStore.loadPreference()?.choice == choice {
                preferenceStore.savePreference(
                    SavedDecisionPreference(choice: activeChoice, dailyCapCents: dailyCapCents)
                )
            }
            await onSelectionChanged()
        }
        return removed
    }
}

/// Standard activating macOS window presenting `DecisionSettings` from the menu bar
/// (`"Decision model…"`). Clears its `contentView` whenever closed so no key-entry field buffer or
/// view state stays in memory after dismissal.
@MainActor
public final class DecisionSettingsWindow: NSObject, NSWindowDelegate {
    public static let windowTitle = "Decision model"
    private let host: DecisionSettingsHost
    private var window: NSWindow?
    private var hasCentered = false

    public init(host: DecisionSettingsHost) {
        self.host = host
        super.init()
    }

    public var isOpen: Bool {
        window?.isVisible ?? false
    }

    public var hasContentView: Bool {
        window?.contentView != nil
    }

    public func show(selecting initialChoice: DecisionChoice? = nil) {
        Task { @MainActor [weak self] in
            await self?.open(selecting: initialChoice, orderFront: true)
        }
    }

    public func open(selecting initialChoice: DecisionChoice? = nil, orderFront: Bool = true) async {
        Self.installStandardEditMenuIfNeeded()
        await host.refresh()

        let rootView = DecisionSettings(
            active: host.activeChoice,
            initialSelection: initialChoice,
            dailyCapCents: host.dailyCapCents,
            saved: host.savedChoices,
            fallback: host.fallbackNotice,
            commands: host
        )
        let hosting = NSHostingView(rootView: rootView)
        let fit = hosting.fittingSize
        let size = NSSize(width: max(560, fit.width), height: max(360, fit.height))

        let w = window ?? makeWindow(size: size)
        window = w
        w.contentView = hosting
        w.setContentSize(size)
        if !hasCentered {
            w.center()
            hasCentered = true
        }
        if orderFront {
            NSApplication.shared.activate()
            w.makeKeyAndOrderFront(nil)
        }
    }

    public func close() {
        window?.orderOut(nil)
        window?.contentView = nil
    }

    public func windowWillClose(_ notification: Notification) {
        window?.contentView = nil
    }

    private func makeWindow(size: NSSize) -> NSWindow {
        let w = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        w.title = Self.windowTitle
        w.isReleasedWhenClosed = false
        w.level = NSWindow.Level(rawValue: AgentCursorOverlay.aboveLevelRawValue)
        w.delegate = self
        return w
    }

    /// Accessory (`LSUIElement`) apps have no default menu bar, which disables standard responder-chain
    /// shortcuts (`⌘V` paste, `⌘C` copy, `⌘X` cut, `⌘A` select all, `⌘W` close window) in AppKit /
    /// SwiftUI text and secure fields unless an Edit menu is installed on `NSApplication.shared`.
    public static func installStandardEditMenuIfNeeded() {
        let app = NSApplication.shared
        guard app.mainMenu == nil else { return }

        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        app.mainMenu = mainMenu
    }
}
