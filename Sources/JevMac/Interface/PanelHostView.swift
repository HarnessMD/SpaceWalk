import SwiftUI

/// The agent panel bound to its host (wiring card, item 2). The host is observable, so the
/// panel redraws when the runner or the loop changes what it shows.
public struct PanelHostView: View {
    let host: PanelHost
    let startup: LocalModelStartupHost?
    let settings: DecisionSettingsHost?
    let onOpenDecisionSettings: (() -> Void)?
    @State private var draft = ""

    public init(
        host: PanelHost,
        startup: LocalModelStartupHost? = nil,
        settings: DecisionSettingsHost? = nil,
        onOpenDecisionSettings: (() -> Void)? = nil
    ) {
        self.host = host
        self.startup = startup
        self.settings = settings
        self.onOpenDecisionSettings = onOpenDecisionSettings
    }

    public var body: some View {
        if let startup {
            LocalModelStartupView(
                host: startup,
                isTaskActive: host.activity.active,
                onOpenDecisionSettings: onOpenDecisionSettings
            ) {
                panel
            }
        } else {
            panel
        }
    }

    private var shownActivity: PanelActivity {
        if let hold = startup?.activeVoiceHold {
            return .listening(transcript: hold.transcript, level: Double(hold.level))
        }
        return host.activity
    }

    private var panel: some View {
        AgentPanel(activity: shownActivity, scope: host.scope, draft: $draft, commands: host,
                   model: settings?.panelModel ?? .local,
                   windowVisibility: host.windowVisibility, notice: host.notice,
                   fallback: settings?.fallbackNotice,
                   heard: startup?.activeVoiceHold == nil ? host.request : nil,
                   dock: host.dock,
                   shortcut: startup?.shortcut ?? .defaultShortcut)
    }
}
