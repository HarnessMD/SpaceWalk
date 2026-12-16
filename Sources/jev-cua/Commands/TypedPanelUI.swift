import AppKit
import JevCore
import JevMac
import SwiftUI

/// `run --panel` (wiring card, item 2): the agent panel over the typed loop and the real runner.
///
/// Off by default until the human's VM checks (issue 2):
/// - The live sink refuses all input without SPACEWALK_LIVE_INPUT=vm-only.
/// - Drive mode is off.
/// - Locked actions are refused: the confirmation card is not wired yet, so the confirmer is
///   `DenyingConfirmer`.
/// - The perception has no ScreenReader, so no frame reaches a model before the frames gate (#54).
///
/// It fails closed: without Input Monitoring the runner could not see a takeover, Esc twice or
/// the kill hotkey, while opening apps, menu commands and searches would still run. So no panel.
@MainActor
final class TypedPanelUI {
    let panel: TypedPanel
    let window: NSPanel
    let cursor: AgentCursorOverlay
    let monitor: InputMonitor
    let lock: ActingLock

    static let needsInputMonitoring = "The panel did not open because SpaceWalk can't watch for you taking over. "
        + "Turn on the app that runs jev-cua in System Settings > Privacy & Security > Input Monitoring, then run it again.\n"

    /// Nil, with one sentence on stderr, when Input Monitoring is not granted: no window opens and
    /// nothing can be submitted.
    init?(perception: MacPerception, decider: any Decider, inner: any Executing, lock: ActingLock, ui: RunUI,
          startup: LocalModelStartupHost? = nil) {
        let cursor = AgentCursorOverlay()
        let panel = TypedPanel(perception: perception, decider: decider, inner: inner, lock: lock) { event in
            Task { @MainActor in
                ui.apply(event)
                cursor.handle(event)
            }
        }
        // The user's input reaches the runner: takeover, Esc twice and the kill-switch hotkey.
        let runner = panel.host.runner
        let monitor = InputMonitor { observation in Task { await runner.observe(observation) } }
        guard monitor.start() else {
            FileHandle.standardError.write(Data(Self.needsInputMonitoring.utf8))
            return nil
        }
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: startup == nil ? 380 : 470, height: 260),
                             styleMask: [.titled, .closable, .fullSizeContentView, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isFloatingPanel = true
        window.level = .floating
        window.becomesKeyOnlyIfNeeded = true   // typing an instruction makes it key; buttons don't
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: PanelHostView(host: panel.host, startup: startup))
        window.center()
        window.orderFrontRegardless()
        self.panel = panel; self.window = window; self.cursor = cursor; self.monitor = monitor; self.lock = lock
    }

    /// The mouse corner while voice is paused: voice has nothing to cancel, but a panel request
    /// may be running.
    func stopIfActing() async {
        if lock.holder == .panel { await panel.host.runner.stop() }
    }

    func close() {
        monitor.stop()
        window.orderOut(nil)
    }
}
