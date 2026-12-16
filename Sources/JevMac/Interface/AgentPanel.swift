import SwiftUI

public enum PanelDock: Int, CaseIterable { case left, center, right }
public enum ViewingScope: String, CaseIterable {
    case screen = "Whole screen", window = "This window", pointer = "Near cursor"
}
/// Supplied by the host from the observed window, independent of cursor position.
public enum PanelWindowVisibility: Equatable, Sendable {
    case frontmost
    case covered(app: String?)

    /// The host must hide the window outline while another app covers it.
    public var allowsOutline: Bool { self == .frontmost }

    func label(for scope: ViewingScope) -> String {
        guard scope == .window, case .covered(let app) = self else { return scope.rawValue }
        let name = app?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty || name == "?" ? "Hidden window" : name
    }
}

public enum PanelModel: String {
    case local = "Eos · On this Mac · Free"
    case jev = "Jev · Your key"
    case luna = "gpt-6-luna · Your key"
    case gemini = "Gemini Decision 2 · Your key"
}
public struct PointerNotice: Equatable {
    public let text: String
    public init(app: String, reason: String, seconds: Int) {
        text = "SpaceWalk is using your pointer. Move the mouse to take it back. \(app) · \(reason) · About \(seconds) s"
    }
}

/// The host supplies redacted display text. No screen, audio or input access here.
@MainActor public protocol PanelCommands {
    func stopAll()
    func dock(_ position: PanelDock)
    func drag(horizontalOffset: CGFloat)
    func setScope(_ scope: ViewingScope)
    func revokeHostedVision()
    /// Explicit continuation. The host resumes the runner and replans from a fresh observation.
    func resume()
    /// Starts a fresh task. After pause or Stop, the host must reset the runner before planning.
    func submit(_ draft: String)
}

public enum PanelActivity: Equatable {
    case ready
    /// A request was taken, and the next step isn't known yet.
    case thinking
    case listening(transcript: String, level: Double, step: String? = nil)
    case showing(target: String)
    case acting(step: String)
    case paused(step: String, reason: String = "You took over.")
    case stopped(count: Int)

    var offersNewInstructions: Bool {
        switch self {
        case .paused, .stopped: true
        default: false
        }
    }

    var active: Bool {
        switch self {
        case .ready, .stopped: false
        default: true
        }
    }

    var title: String {
        switch self {
        case .ready: "Ready"
        case .thinking: "Thinking"
        case .listening: "Listening"
        case .showing: "Showing"
        case .acting: "Acting"
        case .paused: "Paused"
        case .stopped: "Stopped"
        }
    }
}

public struct AgentPanel: View {
    let activity: PanelActivity
    let scope: ViewingScope
    let model: PanelModel
    let completed: [String]
    let windowVisibility: PanelWindowVisibility
    let notice: String?
    let fallback: String?
    let pointer: PointerNotice?
    let heard: String?
    let hostedVision: Bool
    let showHints: Bool
    let dock: PanelDock
    let shortcut: PushToTalkShortcut
    @State private var editingInstructions = false
    @FocusState private var instructionsFocused: Bool
    @State private var choosingScope = false
    @State private var escape: ContinuousClock.Instant?
    let commands: any PanelCommands
    @Binding var draft: String
    @Environment(\.accessibilityReduceMotion) private var reduced

    public init(activity: PanelActivity, scope: ViewingScope, draft: Binding<String>, commands: any PanelCommands,
                model: PanelModel = .local, completed: [String] = [],
                windowVisibility: PanelWindowVisibility = .frontmost, notice: String? = nil,
                fallback: String? = nil, pointer: PointerNotice? = nil, heard: String? = nil,
                hostedVision: Bool = false, showHints: Bool = true, dock: PanelDock = .center,
                shortcut: PushToTalkShortcut = .defaultShortcut) {
        self.pointer = pointer
        self.heard = heard
        self.hostedVision = hostedVision
        self.showHints = showHints
        self.dock = dock
        self.shortcut = shortcut
        self.model = model
        self.completed = completed
        self.windowVisibility = windowVisibility
        self.notice = notice
        self.fallback = fallback
        self.activity = activity
        self.scope = scope
        self._draft = draft
        self.commands = commands
    }

    private var paused: Bool {
        if case .paused = activity { return true }
        return false
    }

    private var statusColor: Color {
        if paused { return .yellow }
        return activity.active ? Color(red: 0.36, green: 0.24, blue: 0.96) : Color(white: 0.37)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Label("SpaceWalk", systemImage: "cursorarrow.rays").font(.headline)
                    .gesture(DragGesture(minimumDistance: 12, coordinateSpace: .global)
                        .onChanged { commands.drag(horizontalOffset: $0.translation.width) }
                        .onEnded {
                            let delta = $0.translation.width
                            let shift = abs(delta) < 36 ? 0 : (delta > 0 ? 1 : -1)
                            commands.dock(PanelDock(rawValue: dock.rawValue + shift) ?? dock)
                        })
                    .accessibilityAction(named: "Dock top left") { commands.dock(.left) }
                    .accessibilityAction(named: "Dock top centre") { commands.dock(.center) }
                    .accessibilityAction(named: "Dock top right") { commands.dock(.right) }
                Text(activity.title).bold()
                    .padding(.horizontal, 9).padding(.vertical, 4)
                    .background(statusColor, in: Capsule())
                    .foregroundStyle(paused ? Color.black : Color.white)
                Spacer()
                Button(action: commands.stopAll) {
                    Label("Stop", systemImage: "stop.fill").fontWeight(.semibold)
                        .padding(.horizontal, 12).padding(.vertical, 3)
                }
                .buttonStyle(.borderedProminent).tint(activity.active ? Color(red: 0.70, green: 0.09, blue: 0.09) : Color.gray)
                .disabled(!activity.active)
                .opacity(activity.active ? 1 : 0.65)
                .accessibilityLabel("Stop all actions")
            }
            context
            if let pointer {
                Label(pointer.text, systemImage: "cursorarrow")
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(10).background(.yellow.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
                    .onChange(of: pointer.text, initial: true) {
                        AccessibilityNotification.Announcement(pointer.text).post()
                    }
            }
            if let heard, activity.active { Text("You said “\(heard)”") }
            if let fallback {
                Label(fallback, systemImage: "exclamationmark.triangle.fill")
                    .padding(8).background(.orange.opacity(0.2), in: RoundedRectangle(cornerRadius: 8))
            }
            if !completed.isEmpty {
                Label(completed.suffix(3).joined(separator: "  ›  "), systemImage: "checkmark.circle")
                    .font(.callout)
            }
            content.font(.title3).fixedSize(horizontal: false, vertical: true)
            if let notice, !notice.isEmpty {
                Label {
                    Text(verbatim: notice).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                .padding(8).background(.orange.opacity(0.2), in: RoundedRectangle(cornerRadius: 8))
                .onChange(of: notice, initial: true) {
                    AccessibilityNotification.Announcement(notice).post()
                }
            }
            if showHints || activity.offersNewInstructions {
                Divider()
                if activity.offersNewInstructions && editingInstructions {
                    TextField("New instructions", text: $draft)
                        .textFieldStyle(.plain)
                        .foregroundStyle(.primary)
                        .padding(7)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                        .accessibilityLabel("New instructions")
                        .focused($instructionsFocused)
                        .onAppear { instructionsFocused = true }
                        .onSubmit(submitNewTask)
                    HStack {
                        Spacer()
                        Button("Cancel") { editingInstructions = false }
                        Button("Start new task", action: submitNewTask)
                            .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                } else {
                    HStack(alignment: activity.offersNewInstructions ? .top : .center) {
                        if activity.active || !activity.offersNewInstructions {
                            HStack(spacing: 4) {
                                Text("esc").padding(3).background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
                                Text("esc").padding(3).background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
                                Text("Stop")
                            }.accessibilityElement(children: .ignore).accessibilityLabel("Escape twice to stop")
                        }
                        Spacer()
                        if activity.offersNewInstructions {
                            VStack(spacing: 3) {
                                Button("Give new instructions") { editingInstructions = true }
                                Text("or hold \(shortcut.display)").font(.callout)
                                    .accessibilityLabel("Or hold \(shortcut.spoken) to talk")
                            }
                            if paused { Button("Resume", action: commands.resume) }
                        } else if case .listening = activity {
                            Text("Release to finish")
                        } else {
                            Label("\(shortcut.display) · Tap to open · Hold to talk", systemImage: "mic.slash")
                                .accessibilityLabel("\(shortcut.spoken). Tap to open. Hold to talk")
                        }
                    }.foregroundStyle(.primary)
                }
            }
        }
        .padding(18).frame(width: 470, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(paused ? Color.yellow : .secondary.opacity(0.4)))
        .onChange(of: activity) { editingInstructions = false }
        .onKeyPress(.escape, phases: .down) { _ in
            let now = ContinuousClock.now
            if let last = escape, now - last <= .seconds(1) {
                escape = nil
                commands.stopAll()
            } else {
                escape = now
            }
            return .handled
        }
    }

    private func send() {
        if !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { commands.submit(draft) }
    }

    private func submitNewTask() {
        guard activity.offersNewInstructions, editingInstructions,
              !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        editingInstructions = false
        commands.submit(draft)
    }

    @ViewBuilder private var context: some View {
        HStack {
            Button { choosingScope = true } label: {
                HStack(spacing: 4) {
                    Label("Seeing: \(windowVisibility.label(for: scope))", systemImage: "eye")
                    Image(systemName: "chevron.down").accessibilityHidden(true)
                }
                .padding(6).background(.quaternary, in: Capsule())
            }
            .buttonStyle(.plain)
            .popover(isPresented: $choosingScope) {
                VStack(alignment: .leading) {
                    ForEach(ViewingScope.allCases, id: \.self) { choice in
                        Button(choice.rawValue) {
                            choosingScope = false
                            commands.setScope(choice)
                        }
                        .accessibilityAddTraits(choice == scope ? .isSelected : [])
                    }
                }.padding()
            }
            Spacer()
            if model == .local {
                Text(model.rawValue)
            } else {
                Label(model.rawValue, systemImage: "cloud.fill")
                    .padding(6).background(.orange.opacity(0.25), in: Capsule())
            }
        }.font(.callout)
        if hostedVision {
            HStack {
                Label("Hosted vision · This session", systemImage: "cloud.fill")
                Spacer()
                Button("Revoke", action: commands.revokeHostedVision)
                    .accessibilityLabel("Revoke hosted vision for this session")
            }.padding(8).background(.orange.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    @ViewBuilder private var content: some View {
        switch activity {
        case .ready:
            HStack(spacing: 10) {
                TextField("Ask SpaceWalk…", text: $draft)
                    .textFieldStyle(.plain).accessibilityLabel("Your request")
                    .onSubmit(send)
                Button("Send", action: send)
                    .buttonStyle(.borderedProminent).font(.body)
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        case .thinking:
            HStack(spacing: 10) {
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text("Thinking…")
            }
        case let .listening(transcript, level, step):
            HStack(spacing: 12) {
                Image(systemName: "mic.fill").accessibilityLabel("Microphone on")
                HStack(spacing: 3) {
                    ForEach(0..<9) { index in
                        let sample = [4, 10, 18, 9, 22, 14, 6, 12, 4][index]
                        Capsule().frame(width: 3, height: 4 + Double(sample) * min(max(level, 0), 1))
                    }
                }
                .foregroundStyle(Color(red: 0.52, green: 0.39, blue: 0.95))
                .frame(height: 26).animation(reduced ? nil : .easeOut(duration: 0.08), value: level)
                .accessibilityHidden(true)
                Text(verbatim: transcript.isEmpty ? "Speak now…" : transcript)
            }
            if let step { Label(step, systemImage: "play.fill") }
        case .showing(let target):
            VStack(alignment: .leading, spacing: 5) {
                Label(target, systemImage: "eye")
                Text("Nothing will be clicked.").font(.body)
            }
        case .acting(let step):
            Text(verbatim: step)
        case .stopped(let count):
            Text(count == 1 ? "Stopped. 1 step done. Nothing else will happen." : "Stopped. \(count) steps done. Nothing else will happen.")
        case .paused(let step, let reason):
            VStack(alignment: .leading, spacing: 5) {
                Label { Text(verbatim: step) } icon: {
                    Image(systemName: "pause.fill").foregroundStyle(.black)
                        .padding(4).background(.yellow, in: Circle())
                }
                Text(verbatim: reason).font(.body)
            }
        }
    }
}

#if DEBUG
struct SampleCommands: PanelCommands {
    func stopAll() {}
    func dock(_ position: PanelDock) {}
    func drag(horizontalOffset: CGFloat) {}
    func setScope(_ scope: ViewingScope) {}
    func revokeHostedVision() {}
    func resume() {}
    func submit(_ draft: String) {}
}

struct AgentPanelPreviews: PreviewProvider {
    static var previews: some View {
        VStack {
            ForEach([PanelActivity.ready, .listening(transcript: "Find the launch notes", level: 0.8, step: "Opening Notes"),
                     .showing(target: "Launch notes"), .acting(step: "Opening Notes"), .paused(step: "Find the launch notes")], id: \.title) {
                AgentPanel(activity: $0, scope: .window, draft: .constant(""), commands: SampleCommands())
            }
        }.padding()
    }
}
#endif
