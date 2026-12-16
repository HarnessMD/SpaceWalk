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
@MainActor
final class TypedPanelUI {
    let panel: TypedPanel
    let window: NSPanel
    let cursor: AgentCursorOverlay
    let monitor: InputMonitor

    init(perception: MacPerception, decider: any Decider, inner: any Executing, ui: RunUI) {
        let cursor = AgentCursorOverlay()
        let panel = TypedPanel(perception: perception, decider: decider, inner: inner) { event in
            Task { @MainActor in
                ui.apply(event)
                cursor.handle(event)
            }
        }
        // The user's input reaches the runner: takeover, Esc twice and the kill-switch hotkey.
        let runner = panel.host.runner
        let monitor = InputMonitor { observation in Task { await runner.observe(observation) } }
        if !monitor.start() {
            FileHandle.standardError.write(Data("warning: Input Monitoring not granted; the panel cannot see you take over\n".utf8))
        }
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 260),
                             styleMask: [.titled, .closable, .fullSizeContentView, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isFloatingPanel = true
        window.level = .floating
        window.becomesKeyOnlyIfNeeded = true   // typing an instruction makes it key; buttons don't
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: PanelHostView(host: panel.host))
        window.center()
        window.orderFrontRegardless()
        self.panel = panel; self.window = window; self.cursor = cursor; self.monitor = monitor
    }

    /// The panic path (mouse to the corner) stops the panel's task too.
    func stop() async { await panel.host.runner.stop() }

    func close() {
        monitor.stop()
        window.orderOut(nil)
    }
}
