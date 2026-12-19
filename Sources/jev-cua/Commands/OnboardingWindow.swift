import AppKit
import JevMac
import SwiftUI

/// The only window there is until SpaceWalk is set up: the four permissions, then the model (`OnboardingView`).
/// It comes back with the permissions alone when one is switched off later.
@MainActor
final class OnboardingWindow: NSObject, NSWindowDelegate {
    static let doneKey = "onboardingDone"
    static var isDone: Bool { UserDefaults.standard.bool(forKey: doneKey) }

    private let gate: PermissionGate
    private let window: NSWindow
    private var finish: (() -> Void)?
    /// What the close button does. Before the app is set up there is nothing to come back to, so it quits.
    var onClose: () -> Void = { NSApplication.shared.terminate(nil) }

    init(gate: PermissionGate) {
        self.gate = gate
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 410),
                          styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        super.init()
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.title = "Set up SpaceWalk"
        window.isReleasedWhenClosed = false
        window.level = .floating   // System Settings opens in front of everything else
        window.delegate = self
        window.center()
    }

    /// At launch: returns once all four permissions are on and the model was chosen. Says whether this was the first
    /// set-up on this Mac; it returns at once when there is nothing left to do.
    func run(settings: DecisionSettingsHost) async -> Bool {
        let first = !Self.isDone
        guard first || !gate.isOpen else { return false }
        await withCheckedContinuation { done in
            present(settings: settings, permissionsOnly: !first) { done.resume() }
        }
        UserDefaults.standard.set(true, forKey: Self.doneKey)
        return first
    }

    /// `finished` is called once, when the person is through.
    func present(settings: DecisionSettingsHost, permissionsOnly: Bool, finished: @escaping () -> Void = {}) {
        finish = finished
        let hosting = NSHostingView(rootView: OnboardingView(gate: gate, settings: settings, permissionsOnly: permissionsOnly) { [weak self] in
            guard let self, let finish = self.finish else { return }
            self.finish = nil
            hide()
            finish()
        })
        hosting.sizingOptions = []
        window.contentView = hosting
        window.setContentSize(NSSize(width: 480, height: 410))
        show()
    }

    func show() {
        UserScreen.bring(window)
        NSApplication.shared.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func hide() { window.orderOut(nil) }

    func windowShouldClose(_ sender: NSWindow) -> Bool { onClose(); return false }
}
