import SwiftUI

/// The host supplies redacted display text. No screen, audio or input access here.
@MainActor public protocol PanelCommands {
    func stopAll()
    func resume()
    func submit(_ draft: String)
}

public enum PanelActivity: Equatable {
    case ready
    case listening(transcript: String, level: Double)
    case acting(step: String)
    case paused(step: String)

    var title: String {
        switch self {
        case .ready: "Ready"
        case .listening: "Listening"
        case .acting: "Acting"
        case .paused: "Paused"
        }
    }
}

public struct AgentPanel: View {
    let activity: PanelActivity
    let scope: String
    let commands: any PanelCommands
    @Binding var draft: String
    @Environment(\.accessibilityReduceMotion) private var reduced

    public init(activity: PanelActivity, scope: String, draft: Binding<String>, commands: any PanelCommands) {
        self.activity = activity
        self.scope = scope
        self._draft = draft
        self.commands = commands
    }

    private var paused: Bool {
        if case .paused = activity { return true }
        return false
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Label("SpaceWalk", systemImage: "cursorarrow.rays").font(.headline)
                Text(activity.title).bold()
                    .padding(.horizontal, 9).padding(.vertical, 4)
                    .background(paused ? Color.yellow : Color(red: 0.36, green: 0.24, blue: 0.96), in: Capsule())
                    .foregroundStyle(paused ? Color.black : Color.white)
                Spacer()
                Button(action: commands.stopAll) {
                    Label("Stop", systemImage: "stop.fill").fontWeight(.semibold)
                        .padding(.horizontal, 6)
                }
                .buttonStyle(.borderedProminent).tint(Color(red: 0.70, green: 0.09, blue: 0.09))
                .accessibilityLabel("Stop all actions")
            }
            Label("Seeing: \(scope)", systemImage: "eye").foregroundStyle(.secondary)
            content.font(.title3).fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack {
                Label("Esc twice to stop", systemImage: "escape")
                Spacer()
                if paused {
                    Button("Resume", action: commands.resume)
                } else if case .listening = activity {
                    Text("Release to finish")
                } else {
                    Label("Hold to talk", systemImage: "mic.slash")
                }
            }.foregroundStyle(.secondary)
        }
        .padding(18).frame(width: 470, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(paused ? Color.yellow : .secondary.opacity(0.4)))
        .environment(\.colorScheme, .dark)
    }

    @ViewBuilder private var content: some View {
        switch activity {
        case .ready:
            TextField("Ask SpaceWalk…", text: $draft)
                .textFieldStyle(.plain).accessibilityLabel("Your request")
                .onSubmit { if !draft.isEmpty { commands.submit(draft) } }
        case let .listening(transcript, level):
            HStack(spacing: 12) {
                Image(systemName: "mic.fill").accessibilityLabel("Microphone on")
                HStack(spacing: 3) {
                    ForEach(0..<9) { index in
                        let sample = [4, 10, 18, 9, 22, 14, 6, 12, 4][index]
                        Capsule().frame(width: 3, height: 4 + Double(sample) * (reduced ? 0.7 : min(max(level, 0), 1)))
                    }
                }
                .foregroundStyle(Color(red: 0.74, green: 0.69, blue: 1))
                .frame(height: 26).animation(reduced ? nil : .easeOut(duration: 0.08), value: level)
                .accessibilityHidden(true)
                Text(verbatim: transcript.isEmpty ? "Speak now…" : transcript)
            }
        case .acting(let step):
            Text(verbatim: step)
        case .paused(let step):
            VStack(alignment: .leading, spacing: 5) {
                Label(step, systemImage: "pause.fill").foregroundStyle(.yellow)
                Text("You took over. Choose Resume to continue.").font(.body)
            }
        }
    }
}

#if DEBUG
struct SampleCommands: PanelCommands {
    func stopAll() {}
    func resume() {}
    func submit(_ draft: String) {}
}

struct AgentPanelPreviews: PreviewProvider {
    static var previews: some View {
        VStack {
            ForEach([PanelActivity.ready, .listening(transcript: "Find the launch notes", level: 0.8),
                     .acting(step: "Opening Notes"), .paused(step: "Find the launch notes")], id: \.title) {
                AgentPanel(activity: $0, scope: "Notes · This window", draft: .constant(""), commands: SampleCommands())
            }
        }.padding()
    }
}
#endif
