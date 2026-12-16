import AppKit
import JevCore
import JevMac
import SwiftUI

/// `run --panel` (wiring card, item 2): the agent panel over the typed loop and the real runner.
///
/// Off by default until the human's VM checks (issue 2):
/// - The live sink refuses all input without SPACEWALK_LIVE_INPUT=vm-only.
/// - Drive mode is off.
/// - Locked actions ask on Darrell's confirmation card (`CardConfirmer`; `CardWindow` keeps it
///   off the panel): only Yes approves, once; no answer within the runner's deadline is No.
/// - The perception has no ScreenReader, so no frame reaches a model before the frames gate (#54).
///
/// It fails closed: without Input Monitoring the runner could not see a takeover, Esc twice or
/// the kill hotkey, while opening apps, menu commands and searches would still run. So no panel.
///
/// A dry run (always, outside a VM with live input on) sends nothing, so there is nothing to take over:
/// it opens without watching the keyboard and mouse, and without that permission. A line says it is one.
/// The confirmation card still asks, and a Yes there only lets the dry run show that step.
@MainActor
final class TypedPanelUI {
    let panel: TypedPanel
    let window: NSPanel
    let cursor: AgentCursorOverlay
    let monitor: InputMonitor?
    let lock: ActingLock
    let cards: CardConfirmer
    let cardWindow: CardWindow
    private let closeNote: PanelCloseNote

    static let needsInputMonitoring = "The panel did not open because SpaceWalk can't watch for you taking over. "
        + "Turn on SpaceWalk (or Terminal, if you started it there) in System Settings > Privacy & Security > Input Monitoring, then open it again.\n"

    static let notOpen = "The panel isn't open, so I didn't start that."
    static let dryRunLine = "Dry run: SpaceWalk shows each step and does none of them."

    /// Nil, with one sentence on stderr, when Input Monitoring is not granted: no window opens and
    /// nothing can be submitted. A dry run does not need it.
    init?(perception: MacPerception, decider: any Decider, inner: any Executing, lock: ActingLock, ui: RunUI,
          startup: LocalModelStartupHost? = nil, settings: DecisionSettingsHost? = nil,
          onOpenDecisionSettings: (() -> Void)? = nil, dryRun: Bool, log: RunLog) {
        let cursor = AgentCursorOverlay()
        let cards = CardConfirmer(timeoutMs: ActionRunner.Timing().confirmTimeoutMs)
        let panel = TypedPanel(perception: perception, decider: decider, inner: inner, confirmer: cards.asker, lock: lock, apps: InstalledApps.entries(), dryRun: dryRun, log: log) { event in
            Task { @MainActor in
                ui.apply(event)
                cursor.handle(event)
                if case .executed = event {
                    await settings?.syncFallbackNotice()
                }
            }
        }
        // The user's input reaches the runner: takeover, Esc twice and the kill-switch hotkey.
        let runner = panel.host.runner
        let monitor = dryRun ? nil : InputMonitor { observation in Task { await runner.observe(observation) } }
        guard monitor?.start() ?? true else {
            FileHandle.standardError.write(Data(Self.needsInputMonitoring.utf8))
            return nil
        }
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: startup == nil ? 380 : 470, height: 260),
                             styleMask: [.titled, .closable, .fullSizeContentView, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isFloatingPanel = true
        // With the card, above the cursor overlay: the overlay never covers the panel's controls.
        window.level = NSWindow.Level(rawValue: AgentCursorOverlay.aboveLevelRawValue)
        window.becomesKeyOnlyIfNeeded = true   // typing an instruction makes it key; buttons don't
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: VStack(spacing: 0) {
            if dryRun {
                Text(Self.dryRunLine).font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity).padding(.top, 4).padding(.horizontal, 12)
            }
            PanelHostView(
                host: panel.host,
                startup: startup,
                settings: settings,
                onOpenDecisionSettings: onOpenDecisionSettings
            )
        })
        window.center()
        UserScreen.bring(window)
        window.orderFrontRegardless()
        let host = panel.host
        cards.onStopAll = { host.stopAll() }
        let closeNote = PanelCloseNote(ui: ui)
        window.delegate = closeNote
        self.closeNote = closeNote
        self.cards = cards
        self.cardWindow = CardWindow(cards: cards, below: window)
        self.panel = panel; self.window = window; self.cursor = cursor; self.monitor = monitor; self.lock = lock
    }

    /// The mouse corner while voice is paused: voice has nothing to cancel, but a panel request
    /// may be running.
    func stopIfActing() async {
        await panel.host.stopIfActing()
    }

    /// On the display the user is on: with two displays the plan was shown on the other one.
    func show() {
        UserScreen.bring(window)
        window.orderFrontRegardless()
    }

    /// A spoken request. The panel shows it, also after it was closed: nothing runs out of sight.
    func submit(_ words: String) {
        show()
        panel.host.submit(words)
    }

    func close() {
        monitor?.stop()
        cardWindow.close()
        cursor.close()
        window.orderOut(nil)
    }
}

/// The panel's close button hides the panel, not the app: the notch and push-to-talk stay. That has to be
/// said, or the notch looks like something left behind by an app that has quit.
@MainActor
final class PanelCloseNote: NSObject, NSWindowDelegate {
    static let quietKey = "panelCloseNoteOff"
    private weak var ui: RunUI?

    init(ui: RunUI) { self.ui = ui }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        guard let ui else { return false }
        guard !UserDefaults.standard.bool(forKey: Self.quietKey) else {
            ui.apply(.notice("SpaceWalk is still running. To quit, use its menu bar icon."))
            return false
        }
        let alert = NSAlert()
        alert.messageText = "SpaceWalk is still running"
        alert.informativeText = "You closed the panel. You can still hold \(ui.hotKeyDisplay) to talk.\n\n"
            + "To open the panel again or to quit, click SpaceWalk's microphone icon in the menu bar."
        alert.addButton(withTitle: "Keep Running")
        alert.addButton(withTitle: "Quit SpaceWalk")
        alert.showsSuppressionButton = true
        NSApplication.shared.activate(ignoringOtherApps: true)
        let answer = alert.runModal()
        if alert.suppressionButton?.state == .on { UserDefaults.standard.set(true, forKey: Self.quietKey) }
        if answer == .alertSecondButtonReturn { ui.quit() }
        return false
    }
}
