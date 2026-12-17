import AppKit
import JevCore
import JevMac
import SwiftUI

/// `run --panel` (wiring card, item 2): the agent panel over the typed loop and the real runner.
///
/// Until the human's VM checks (issue 2):
/// - The live sink refuses all input unless `LiveInput` allows it: the VM variable, or the "Live actions"
///   menu switch, which the person turns on and confirms in the running app (`setLive`).
/// - Drive mode is off.
/// - Locked actions ask on Darrell's confirmation card (`CardConfirmer`; `CardWindow` keeps it
///   off the panel): only Yes approves, once; no answer within the runner's deadline is No.
/// - No picture reaches a model. The perception reads text from the screen on this Mac while a request runs, and
///   only that text goes to the decider, which can be a hosted one (the person's yes, 18 December 2026).
///
/// It fails closed: without Input Monitoring the runner could not see a takeover, Esc twice or
/// the kill hotkey, while opening apps, menu commands and searches would still run. So no panel.
///
/// A dry run (the default outside a VM with live input on) sends nothing, so there is nothing to take over:
/// it opens without watching the keyboard and mouse, and without that permission. A line says it is one.
/// Turning the switch on starts the watching first, and fails without the permission.
/// The confirmation card still asks, and a Yes there only lets the dry run show that step.
@MainActor
final class TypedPanelUI {
    let panel: TypedPanel
    let window: NSPanel
    let cursor: AgentCursorOverlay
    private(set) var monitor: InputMonitor?
    private let live: LiveState
    let lock: ActingLock
    let cards: CardConfirmer
    let cardWindow: CardWindow
    private let closeNote: PanelCloseNote

    static let needsInputMonitoring = "The panel did not open because SpaceWalk can't watch for you taking over. "
        + "Turn on SpaceWalk (or Terminal, if you started it there) in System Settings > Privacy & Security > Input Monitoring, then open it again.\n"

    static let notOpen = "The panel isn't open, so I didn't start that."
    static let dryRunLine = "Dry run: SpaceWalk shows each step and does none of them."
    static let liveLine = "LIVE: SpaceWalk clicks and types for real. Press Esc twice to stop. Clicking or typing in the app it's using pauses it."

    /// Nil, with one sentence on stderr, when Input Monitoring is not granted: no window opens and
    /// nothing can be submitted. A dry run does not need it.
    init?(perception: MacPerception, decider: any Decider, inner: any Executing, lock: ActingLock, ui: RunUI,
          startup: LocalModelStartupHost? = nil, settings: DecisionSettingsHost? = nil, handsFree: HandsFree? = nil,
          onOpenDecisionSettings: (() -> Void)? = nil, dryRun: Bool, log: RunLog) {
        let cursor = AgentCursorOverlay()
        let cards = CardConfirmer(timeoutMs: ActionRunner.Timing().confirmTimeoutMs)
        let panel = TypedPanel(perception: perception, decider: decider, inner: inner, confirmer: cards.asker, lock: lock, apps: InstalledApps.entries(),
                               dryRun: dryRun && !LiveInput.isSwitchedOn, log: log) { event in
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
        let live = LiveState(isOn: !dryRun)
        self.live = live
        let size = NSSize(width: 480, height: 360)
        let window = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                             styleMask: [.titled, .closable, .fullSizeContentView, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isFloatingPanel = true
        // With the card, above the cursor overlay: the overlay never covers the panel's controls.
        window.level = NSWindow.Level(rawValue: AgentCursorOverlay.aboveLevelRawValue)
        window.becomesKeyOnlyIfNeeded = true   // typing an instruction makes it key; buttons don't
        window.isReleasedWhenClosed = false
        // AppKit owns the outer size. A wrapping notice must not change the
        // window's minimum height or push the controls below the screen.
        let hosting = NSHostingView(rootView: ScrollView(.vertical) {
            VStack(spacing: 8) {
                ModeLine(live: live)
                if let handsFree { ListeningLine(handsFree: handsFree) }
                PanelHostView(
                    host: panel.host,
                    startup: startup,
                    settings: settings,
                    onOpenDecisionSettings: onOpenDecisionSettings
                )
            }
            .frame(width: 470, alignment: .topLeading)
            .padding(.bottom, 20)
        }
        .scrollBounceBehavior(.basedOnSize)
        .padding(.top, 38)
        .frame(width: size.width, height: size.height, alignment: .top)
        .ignoresSafeArea())
        hosting.sizingOptions = []
        window.contentView = hosting
        window.setContentSize(size)
        window.contentMinSize = size
        window.contentMaxSize = size
        if let area = UserScreen.current?.visibleFrame {
            window.setFrameOrigin(NSPoint(x: area.midX - window.frame.width / 2,
                                          y: area.midY - window.frame.height / 2))
        } else {
            window.center()
        }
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

    /// The "Live actions" switch. Returns why it could not be turned on, or nil. What was running ends first:
    /// a request keeps the mode it started in, and turning the switch off makes the sink refuse at once.
    /// `stillHere` is asked last, with no wait before the switch goes on, so a screen lock can't slip in between.
    func setLive(_ on: Bool, stillHere: @MainActor () -> Bool) async -> String? {
        guard on else {
            LiveInput.setSwitch(false)
            await panel.host.stopIfActing()
            monitor?.stop(); monitor = nil
            live.isOn = false
            return nil
        }
        guard Permissions.accessibility(prompt: false) == .authorized else {
            return "Turn on SpaceWalk in System Settings > Privacy & Security > Accessibility, then try again."
        }
        let runner = panel.host.runner
        let watch = InputMonitor { observation in Task { await runner.observe(observation) } }
        guard watch.start() else {
            return "SpaceWalk can't watch for you taking over. Turn it on in System Settings > Privacy & Security > Input Monitoring, then try again."
        }
        await panel.host.stopIfActing()
        guard stillHere() else {
            watch.stop()
            return "The screen locked or the Mac slept while they were turning on. To try again, choose Live actions in the menu."
        }
        monitor?.stop(); monitor = watch
        LiveInput.setSwitch(true)
        live.isOn = true
        show()
        return nil
    }

    /// Shows the panel's "Turn on Live actions" button. It does what the menu item does, dialog and checks included.
    func offerLive(_ turnOn: @escaping () -> Void) { live.turnOn = turnOn }

    /// The panel floats above every dialog, so it would cover the question it has just asked.
    func makeRoomForDialog(_ open: Bool) {
        window.level = open ? .normal : NSWindow.Level(rawValue: AgentCursorOverlay.aboveLevelRawValue)
    }

    func close() {
        LiveInput.setSwitch(false)
        monitor?.stop()
        cardWindow.close()
        cursor.close()
        window.orderOut(nil)
    }
}

/// `ObservableObject`, because JevCore's `Observation` hides the module `@Observable` needs.
@MainActor
final class LiveState: ObservableObject {
    @Published var isOn: Bool
    /// Nil when live actions can't be turned on here (`--dry-run`, or a virtual machine that is live already).
    @Published var turnOn: (() -> Void)?
    init(isOn: Bool) { self.isOn = isOn }
}

/// The line at the top of the panel: a dry run, or acting for real.
private struct ModeLine: View {
    @ObservedObject var live: LiveState
    var body: some View {
        if live.isOn {
            Text(TypedPanelUI.liveLine).font(.callout.bold()).foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)
                .padding(8).frame(maxWidth: .infinity).background(Color.red, in: RoundedRectangle(cornerRadius: 8))
                .padding(.top, 4).padding(.horizontal, 12)
        } else {
            HStack(alignment: .firstTextBaseline) {
                Text(TypedPanelUI.dryRunLine).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let turnOn = live.turnOn {
                    Spacer(minLength: 8)
                    Button("Turn On Live Actions…", action: turnOn)
                }
            }
            .frame(maxWidth: .infinity).padding(.top, 4).padding(.horizontal, 12)
        }
    }
}

/// Whether it listens now, and the one-click mute.
private struct ListeningLine: View {
    @ObservedObject var handsFree: HandsFree
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: handsFree.listening ? "mic.fill" : "mic.slash")
                .foregroundStyle(handsFree.listening ? Color.red : Color.secondary).accessibilityHidden(true)
            Text(handsFree.line).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if handsFree.isOn { Button(handsFree.muted ? "Unmute" : "Mute") { handsFree.toggleMute() } }
        }
        .padding(.top, 4).padding(.horizontal, 12)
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
        let handsFree = ui.handsFree.map { $0.isOn && !$0.muted } ?? false
        alert.informativeText = "You closed the panel. " + (handsFree ? "SpaceWalk still listens. Press \(ui.hotKeyDisplay) to mute it." : "You can still hold \(ui.hotKeyDisplay) to talk.") + "\n\n"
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
