import SwiftUI

/// The agent panel bound to its host (wiring card, item 2). The host is observable, so the
/// panel redraws when the runner or the loop changes what it shows.
public struct PanelHostView: View {
    let host: PanelHost
    let startup: LocalModelStartupHost?
    @State private var draft = ""

    public init(host: PanelHost, startup: LocalModelStartupHost? = nil) {
        self.host = host
        self.startup = startup
    }

    public var body: some View {
        if let startup {
            LocalModelStartupView(host: startup, isTaskActive: host.activity.active) {
                panel
            }
        } else {
            panel
        }
    }

    private var panel: some View {
        AgentPanel(activity: host.activity, scope: host.scope, draft: $draft, commands: host,
                   windowVisibility: host.windowVisibility, notice: host.notice, dock: host.dock,
                   shortcut: startup?.shortcut ?? .defaultShortcut)
    }
}
