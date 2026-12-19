import AppKit
import Observation
import JevCore
import JevMac
import SwiftUI

/// `run --panel` (wiring card, item 2): the agent panel over the typed loop and the real runner.
///
/// Until the human's VM checks (issue 2):
/// - The live sink refuses all input unless `LiveInput` allows it: the VM variable, or the "Live actions"
///   menu switch, which the person turns on and confirms in the running app (`setLive`).
/// - Drive mode is off.
/// - Screen text comes from local perception. Only the hard planner may receive a window picture, with Vision enabled.
///
/// It fails closed: without Input Monitoring the runner could not see a takeover, Esc twice or
/// the kill hotkey, while opening apps, menu commands and searches would still run. So no panel.
///
/// A dry run (the default outside a VM with live input on) sends nothing, so there is nothing to take over:
/// it opens without watching the keyboard and mouse, and without that permission. A line says it is one.
/// Turning the switch on starts the watching first, and fails without the permission.
@MainActor
final class TypedPanelUI {
    let panel: TypedPanel
    let window: NSPanel
    let cursor: AgentCursorOverlay
    private(set) var monitor: InputMonitor?
    private let live: LiveState
    let lock: ActingLock
    let cards: CardConfirmer
    private let closeNote: PanelCloseNote
    /// The trained picker, when installed: live mode's decision loop reads partial words with the same one.
    let picker: (any CommandPicker)?
    let apps: [Config.AppEntry]

    static let needsInputMonitoring = "The panel did not open because SpaceWalk can't watch for you taking over. "
        + "Turn on SpaceWalk (or Terminal, if you started it there) in System Settings > Privacy & Security > Input Monitoring, then open it again.\n"

    static let notOpen = "The panel isn't open, so I didn't start that."
    static let dryRunLine = "Dry run: SpaceWalk shows each step and does none of them."
    static let liveLine = "LIVE: SpaceWalk clicks and types for real. Press Esc twice to stop. Clicking or typing in the app it's using pauses it."

    /// Nil, with one sentence on stderr, when Input Monitoring is not granted: no window opens and
    /// nothing can be submitted. A dry run does not need it.
    init?(perception: MacPerception, hardPlanner: HardPlanner, decider: any Decider, inner: any Executing, lock: ActingLock, ui: RunUI,
          startup: LocalModelStartupHost? = nil, settings: DecisionSettingsHost? = nil, handsFree: HandsFree? = nil,
          onOpenDecisionSettings: (() -> Void)? = nil, dryRun: Bool, log: RunLog) {
        let cursor = AgentCursorOverlay()
        let cards = CardConfirmer(timeoutMs: ActionRunner.Timing().confirmTimeoutMs)
        let apps = InstalledApps.entries()
        // The trained picker and planner, when installed: found and warmed now, off the main thread.
        let models = OnDeviceModels.installed(apps: apps, log: log)
        let panel = TypedPanel(perception: perception, decider: decider, inner: inner, lock: lock, apps: apps,
                               dryRun: dryRun && !LiveInput.isSwitchedOn, log: log, hardPlanner: hardPlanner, models: models) { event in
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
        let monitor = dryRun ? nil : InputMonitor { [manual = panel.history.manual] observation in
            manual.observe(observation)
            Task { await runner.observe(observation) }
        }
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
        window.isFloatingPanel = false
        window.hidesOnDeactivate = false
        window.level = .normal
        window.becomesKeyOnlyIfNeeded = true   // typing an instruction makes it key; buttons don't
        window.isReleasedWhenClosed = false
        // AppKit owns the outer size. A wrapping notice must not change the
        // window's minimum height or push the controls below the screen.
        let hosting = NSHostingView(rootView: VStack(spacing: 6) {
            ModeLine(live: live)
            if let startup, let settings, let mic = handsFree {
                SimplePanel(host: panel.host, startup: startup, settings: settings,
                            cards: cards, mic: mic, openSettings: { [weak ui] choice in ui?.onShowDecisionSettings?(choice) },
                            changeMode: { on in
                    Task { @MainActor in
                        await mic.setOn(on)
                        UserDefaults.standard.set(!mic.isOn, forKey: RunUI.holdToTalkKey)
                    }
                })
            } else {
                LegacyPanel(host: panel.host, cards: cards, startup: startup, settings: settings,
                            openSettings: onOpenDecisionSettings)
            }
        }
        .padding(.top, 34)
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
        let closeNote = PanelCloseNote(ui: ui, cards: cards)
        window.delegate = closeNote
        self.closeNote = closeNote
        self.picker = models.picker; self.apps = apps
        self.cards = cards
        self.panel = panel; self.window = window; self.cursor = cursor; self.monitor = monitor; self.lock = lock
        watchQuestion()
    }

    private var closed = false

    // A hidden panel has no reliable SwiftUI appearance callbacks. Observe
    // only the question here, then update AppKit outside the tracking scope.
    private func watchQuestion() {
        guard !closed else { return }
        let question = withObservationTracking { cards.card } onChange: { [weak self] in
            Task { @MainActor in self?.watchQuestion() }
        }
        guard question != nil else {
            window.level = .normal
            return
        }
        window.level = NSWindow.Level(rawValue: AgentCursorOverlay.aboveLevelRawValue)
        show()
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

    /// The notch opens the same window for both the task and its inline question.
    func open() { show() }

    /// A spoken request. The notch shows it, with Stop, so the panel stays where it is, open or closed.
    func submit(_ words: String) {
        panel.host.submit(words)
    }

    /// The "Live actions" switch. Returns why it could not be turned on, or nil. What was running ends first:
    /// a request keeps the mode it started in, and turning the switch off makes the sink refuse at once.
    /// `stillHere` is asked last, with no wait before the switch goes on, so a screen lock can't slip in between.
    func setLive(_ on: Bool, stillHere: @MainActor () -> Bool) async -> String? {
        guard on else {
            LiveInput.setSwitch(false)
            await panel.host.stopIfActing()
            panel.history.manual.invalidate()
            monitor?.stop(); monitor = nil
            live.isOn = false
            return nil
        }
        guard Permissions.accessibility(prompt: false) == .authorized else {
            return "Turn on SpaceWalk in System Settings > Privacy & Security > Accessibility, then try again."
        }
        let runner = panel.host.runner
        let watch = InputMonitor { [manual = panel.history.manual] observation in
            manual.observe(observation)
            Task { await runner.observe(observation) }
        }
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
        return nil
    }

    /// Shows the panel's "Turn on Live actions" button. It does what the menu item does, dialog and checks included.
    func offerLive(_ turnOn: @escaping () -> Void) { live.turnOn = turnOn }

    /// The main window stays below modal dialogs.
    func makeRoomForDialog(_ open: Bool) {
        window.level = open || cards.card == nil ? .normal : NSWindow.Level(rawValue: AgentCursorOverlay.aboveLevelRawValue)
    }

    func close() {
        closed = true
        LiveInput.setSwitch(false)
        monitor?.stop()
        cards.retire()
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

/// Used by panel hosts without the hands-free service.
private struct LegacyPanel: View {
    let host: PanelHost
    let cards: CardConfirmer
    let startup: LocalModelStartupHost?
    let settings: DecisionSettingsHost?
    let openSettings: (() -> Void)?

    var body: some View {
        if let card = cards.card {
            ConfirmationCard(request: card, inline: true).id(card.id)
        } else {
            ScrollView {
                PanelHostView(host: host, startup: startup, settings: settings,
                              onOpenDecisionSettings: openSettings)
            }
        }
    }
}

/// A simulation must never look like a live session.
private struct ModeLine: View {
    @ObservedObject var live: LiveState
    var body: some View {
        if !live.isOn {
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

/// The panel's close button hides the panel, not the app: the notch and push-to-talk stay. That has to be
/// said, or the notch looks like something left behind by an app that has quit.
@MainActor
final class PanelCloseNote: NSObject, NSWindowDelegate {
    static let quietKey = "panelCloseNoteOff"
    private weak var ui: RunUI?

    private let cards: CardConfirmer
    init(ui: RunUI, cards: CardConfirmer) { self.ui = ui; self.cards = cards }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if let card = cards.card { cards.resolve(id: card.id, decision: .no) }
        sender.orderOut(nil)
        guard let ui else { return false }
        guard !UserDefaults.standard.bool(forKey: Self.quietKey) else {
            ui.apply(.notice("SpaceWalk is still running. To quit, use its menu bar icon."))
            return false
        }
        let alert = NSAlert()
        alert.messageText = "SpaceWalk is still running"
        let listening = ui.handsFree.map { $0.isOn && !$0.muted } ?? false
        alert.informativeText = "You closed the panel. " + (listening ? "SpaceWalk still listens. Mute it from the menu bar." : "SpaceWalk stays in the menu bar.") + "\n\n"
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
