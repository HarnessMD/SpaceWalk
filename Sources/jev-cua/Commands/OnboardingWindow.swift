import AppKit
import JevMac
import SwiftUI

/// The only window there is until all four permissions are on. It comes back when one is switched off later.
/// The view inside is plain on purpose: Darrell's replaces it and needs only the `PermissionGate`.
@MainActor
final class OnboardingWindow: NSObject, NSWindowDelegate {
    private let gate: PermissionGate
    private let window: NSWindow
    private var waiting: [CheckedContinuation<Void, Never>] = []
    /// What the close button does. Before the app is set up there is no menu to come back from, so it quits.
    var onClose: () -> Void = { NSApplication.shared.terminate(nil) }

    init(gate: PermissionGate) {
        self.gate = gate
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 360),
                          styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        super.init()
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.title = "Set up SpaceWalk"
        window.isReleasedWhenClosed = false
        window.level = .floating   // System Settings opens in front of everything else
        window.contentView = NSHostingView(rootView: PermissionSteps(gate: gate))
        window.setContentSize(NSSize(width: 480, height: 360))
        window.delegate = self
        window.center()
    }

    /// Returns at once when all four are on, else shows the window until they are.
    func untilAllOn() async {
        guard !gate.isOpen else { return }
        gate.onChange = { [weak self] open in
            guard let self, open else { return }
            hide()
            let done = waiting; waiting = []
            done.forEach { $0.resume() }
        }
        show()
        await withCheckedContinuation { waiting.append($0) }
    }

    func show() {
        UserScreen.bring(window)
        NSApplication.shared.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func hide() { window.orderOut(nil) }

    func windowShouldClose(_ sender: NSWindow) -> Bool { onClose(); return false }
}

private struct PermissionSteps: View {
    @ObservedObject var gate: PermissionGate

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Set up SpaceWalk").font(.title2.bold())
            Text("SpaceWalk needs these four permissions to work.").foregroundStyle(.secondary)
            ForEach(AppPermission.allCases) { row($0) }
            Spacer(minLength: 0)
            if gate.mayNeedReopen {
                HStack {
                    Text("Turned it on already? macOS may need SpaceWalk to open again.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("Reopen SpaceWalk") { gate.reopen() }
                }
            }
        }
        .padding(24).padding(.top, 8)
        .frame(width: 480, height: 360, alignment: .topLeading)
    }

    private func row(_ permission: AppPermission) -> some View {
        let on = !gate.missing.contains(permission)
        return HStack(spacing: 10) {
            Image(systemName: on ? "checkmark.circle.fill" : "circle").foregroundStyle(on ? Color.green : Color.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(permission.title).fontWeight(gate.step == permission ? .semibold : .regular)
                Text(permission.reason).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if on {
                Text("On").foregroundStyle(.secondary)
            } else if gate.step == permission {
                Button(gate.asked.contains(permission) ? "Open Settings" : "Turn On") { Task { await gate.request(permission) } }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityLabel("Turn on \(permission.title)")
            }
        }
    }
}
