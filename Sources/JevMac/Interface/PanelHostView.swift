import SwiftUI

/// The agent panel bound to its host (wiring card, item 2). The host is observable, so the
/// panel redraws when the runner or the loop changes what it shows.
public struct PanelHostView: View {
    let host: PanelHost
    @State private var draft = ""

    public init(host: PanelHost) { self.host = host }

    public var body: some View {
        AgentPanel(activity: host.activity, scope: host.scope, draft: $draft, commands: host,
                   windowVisibility: host.windowVisibility, notice: host.notice, dock: host.dock)
    }
}
