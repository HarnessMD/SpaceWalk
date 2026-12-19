import SwiftUI
import ServiceManagement

/// One surface for the task, settings and the runner's current question.
public struct SimplePanel: View {
    let host: PanelHost
    let startup: LocalModelStartupHost
    let settings: DecisionSettingsHost
    let cards: CardConfirmer
    @ObservedObject var mic: HandsFree
    let openSettings: (DecisionChoice) -> Void
    let changeMode: (Bool) -> Void
    @State private var draft = ""
    @State private var editing = false
    @State private var escape: ContinuousClock.Instant?
    @State private var dismissed = false
    @State private var done = false

    public init(host: PanelHost, startup: LocalModelStartupHost, settings: DecisionSettingsHost,
                cards: CardConfirmer, mic: HandsFree, openSettings: @escaping (DecisionChoice) -> Void,
                changeMode: @escaping (Bool) -> Void) {
        self.host = host
        self.startup = startup
        self.settings = settings
        self.cards = cards
        self.mic = mic
        self.openSettings = openSettings
        self.changeMode = changeMode
    }

    public var body: some View {
        Group {
            if let card = cards.card {
                ConfirmationCard(request: card, inline: true, hearsNo: mic.listening)
                    .id(card.id)
            } else if editing && !host.activity.active {
                QuickSettings(mic: mic, settings: settings, shortcut: startup.shortcut.display,
                              back: { editing = false }, more: openSettings, changeMode: changeMode)
            } else if !host.activity.active && !startup.canOpenPushToTalk {
                ScrollView {
                    LocalModelStartupView(host: startup, onOpenDecisionSettings: { openSettings(.luna) }) { EmptyView() }
                }
            } else {
                TaskSurface(activity: host.activity, request: host.request ?? "", steps: host.completedSteps,
                            unverified: host.hasUnverifiedStep,
                            notice: dismissed ? nil : host.notice, fallback: settings.fallbackNotice,
                            done: done, heard: startup.activeVoiceHold?.transcript,
                            listening: mic.listening, muted: mic.muted, call: mic.otherAppHasMic ? mic.line : nil,
                            hold: mic.isOn ? nil : startup.shortcut.display, draft: $draft,
                            mute: mic.toggleMute, edit: { editing = true }, stop: host.stopAll,
                            dismiss: { dismissed = true }, submit: host.submit)
            }
        }
        .onChange(of: host.notice) { dismissed = false }
        .onChange(of: host.activity) {
            if host.activity.active { editing = false; dismissed = false }
        }
        .task(id: host.activity) {
            done = host.activity == .ready && !host.completedSteps.isEmpty && host.notice == nil
            if done {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                done = false
            }
        }
        .onKeyPress(.escape, phases: .down) { _ in
            let now = ContinuousClock.now
            if let escape, now - escape <= .seconds(1) {
                self.escape = nil
                if let card = cards.card { card.stop() } else { host.stopAll() }
            } else { escape = now }
            return .handled
        }
    }
}

struct TaskSurface: View {
    let activity: PanelActivity
    let request: String
    let steps: [PanelHost.CompletedStep]
    let unverified: Bool
    let notice: String?
    let fallback: String?
    let done: Bool
    let heard: String?
    let listening, muted: Bool
    let call: String?
    let hold: String?
    @Binding var draft: String
    let mute, edit, stop, dismiss: () -> Void
    let submit: (String) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduced

    @AppStorage("SpaceWalk.didShowFirstRequestHint") private var showedHint = false

    private var microphone: String {
        if let hold { return "Hold \(hold) to talk" }
        if muted { return "Not listening" }
        if call != nil { return "Listening paused" }
        return listening ? "Listening" : "Getting ready to listen"
    }

    private var status: (text: String, color: Color)? {
        switch activity {
        case .thinking: ("Thinking…", .purple)
        case .acting: ("Working", .purple)
        case .paused: ("Paused", .yellow)
        case .showing: ("Showing", .purple)
        default: nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                if let status {
                    Circle().fill(status.color).frame(width: 8, height: 8)
                    Text(status.text).fontWeight(.medium)
                    Spacer()
                }
                Button(action: mute) {
                    HStack(spacing: 7) {
                        Circle().fill(listening ? Color.green : call != nil && !muted ? .orange : .secondary)
                            .frame(width: 8, height: 8)
                        Text(microphone)
                    }
                }.disabled(hold != nil).accessibilityHint(muted ? "Unmute" : "Mute")
                if status == nil { Spacer() }
                Button(action: edit) { Image(systemName: "gearshape").font(.system(size: 16)) }
                    .accessibilityLabel("Settings").disabled(activity.active)
            }.buttonStyle(.plain)
            ScrollViewReader { reader in
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        detail
                        if let fallback { Text(fallback).foregroundStyle(.secondary) }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                }
                .onChange(of: activity) { reader.scrollTo("end", anchor: .bottom) }
                .onChange(of: steps) { reader.scrollTo("end", anchor: .bottom) }
            }
            HStack(spacing: 10) { controls }.controlSize(.large)
        }
        .padding(.horizontal, 24).padding(.bottom, 20)
    }

    private func title(_ text: String) -> some View {
        Text(verbatim: text).font(.system(size: 21, weight: .semibold))
    }

    @ViewBuilder private var detail: some View {
        if !activity.active, let heard {
            title(heard.isEmpty ? "Hearing you…" : heard)
        } else if case .stopped(let count) = activity {
            title("Stopped")
            Text(count == 0 ? "Nothing was done." :
                (count == 1 ? "1 step was done." : "\(count) steps were done.") + " Nothing else will happen.")
            if listening && hold == nil {
                Text("Say “SpaceWalk” first, then what you want.")
            }
        } else if activity == .ready && notice == nil && !done {
            if hold == nil && muted {
                title("I’m not listening")
                Text("Type below, or click Not listening to turn it on.")
            } else if hold == nil, let call {
                title(call)
                Text("Listening starts again when it’s finished.")
            } else if listening && hold == nil && !showedHint && request.isEmpty {
                title("You’re set.")
                Text("Say “Open Notes”.")
                    .onDisappear { showedHint = true }
            } else {
                title("What should I do?")
                Text(hold.map { "Hold \($0) and say it." } ?? (listening ? "Just say it." : "Type below while the microphone starts."))
            }
        } else {
            if !request.isEmpty { title(request) }
            ForEach(steps.indices, id: \.self) { i in
                let step = steps[i]
                Label {
                    Text(verbatim: step.label)
                } icon: {
                    Image(systemName: "checkmark")
                        .opacity(step.verified ? 1 : 0)
                        .accessibilityHidden(true)
                }
                .foregroundStyle(.secondary)
                .accessibilityValue(step.verified ? "Verified" : "Could not verify this step")
            }
            switch activity {
            case .paused(let step, let reason):
                Label(reason + (step.isEmpty ? "" : " Next: " + step), systemImage: "pause.fill")
            case .thinking: working("Thinking…")
            case .acting(let step): working(step.isEmpty ? "Working" : step)
            case .showing(let target): Label(target + ". Nothing will be clicked.", systemImage: "eye")
            case .listening(let words, _, _): title(words)
            default: if done && notice == nil { Text(unverified ? "Not checked." : "Done.").bold() }
            }
            if let notice { Label(notice, systemImage: "exclamationmark.circle") }
        }
    }

    private func working(_ step: String) -> some View {
        HStack {
            if reduced { Image(systemName: "hourglass") } else { ProgressView().controlSize(.small) }
            Text(verbatim: step)
        }
    }

    @ViewBuilder private var controls: some View {
        if activity.active {
            Button(action: stop) { Label("Stop", systemImage: "stop.fill").frame(minWidth: 78) }
                .buttonStyle(.borderedProminent).tint(.red)
            Text(listening && hold == nil ? "or press Esc twice, or say “stop”" : "or press Esc twice").foregroundStyle(.secondary)
        } else if notice != nil && heard == nil {
            Spacer()
            Button("Dismiss", action: dismiss)
            if !request.isEmpty {
                Button("Edit request") { draft = request; dismiss() }
                    .accessibilityHint("Review the request before sending it again")
            }
        } else {
            TextField("", text: $draft)
                .textFieldStyle(.plain)
                .foregroundStyle(.primary)
                .overlay(alignment: .leading) {
                    if draft.isEmpty {
                        Text("Or type it here").foregroundStyle(.secondary)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .padding(.horizontal, 10).frame(height: 34)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color(nsColor: .separatorColor)))
                .accessibilityLabel("Type a request")
                .onSubmit(send)
            if !draft.isEmpty {
                Button(action: send) { Image(systemName: "arrow.up.circle.fill") }.accessibilityLabel("Send")
            }
        }
    }

    private func send() {
        let words = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return }
        submit(words)
        draft = ""
    }
}

private struct QuickSettings: View {
    @ObservedObject var mic: HandsFree
    let settings: DecisionSettingsHost
    let shortcut: String
    let back: () -> Void
    let more: (DecisionChoice) -> Void
    let changeMode: (Bool) -> Void
    @State private var busy = false
    @State private var message: String?
    @State private var login = SMAppService.mainApp.status

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button(action: back) { Label("Settings", systemImage: "chevron.left") }
                .buttonStyle(.plain).accessibilityLabel("Back to task")
            ScrollView {
                VStack(spacing: 0) {
                    row("Listen", mic.isOn ? "Other talk is dropped on this Mac" : nil) {
                        Picker("Listen", selection: Binding(get: { mic.isOn }, set: { changeMode($0) })) {
                            Text("All the time").tag(true)
                            Text("Hold \(shortcut)").tag(false)
                        }.pickerStyle(.segmented).labelsHidden().fixedSize()
                    }
                    Divider()
                    row("Model", settings.activeChoice == .eos ? "Local first. Hard requests and writing use your saved key." :
                        "Requests and screen text go to " + settings.activeChoice.provider) {
                        Menu(settings.activeChoice == .eos ? "On this Mac" : settings.activeChoice.rawValue) {
                            Button("gpt-6-luna (faster)") {
                                if settings.savedChoices.contains(.luna) { select(.luna) } else { more(.luna) }
                            }
                            Button("Jev") {
                                if settings.savedChoices.contains(.jev) { select(.jev) } else { more(.jev) }
                            }
                            Button("On this Mac (slower)") { select(.eos) }
                            Button("Other models…") { more(settings.activeChoice) }
                        }.fixedSize()
                    }
                    if settings.activeChoice != .eos {
                        Divider()
                        row("\(settings.activeChoice.provider) key", "Saved in your Keychain") { Button("Replace") { more(settings.activeChoice) }.buttonStyle(.link) }
                        Divider()
                        row("Daily limit") {
                            Picker("Daily limit", selection: Binding(get: { settings.dailyCapCents },
                                set: { select(settings.activeChoice, cap: $0) })) {
                                ForEach(Array(Set([100, 500, 1000, settings.dailyCapCents])).sorted(), id: \.self) { cap in
                                    Text(Double(cap) / 100, format: .currency(code: "USD")).tag(cap)
                                }
                            }.labelsHidden().fixedSize()
                        }
                    }
                    Divider()
                    row("Automation", "Browser tabs and dark mode via System Events") {
                        Menu("Permissions") {
                            Button("Set up on next launch") {
                                UserDefaults.standard.removeObject(forKey: BrowserAutomation.setupKey)
                                message = "Open your browsers, then reopen SpaceWalk to set up browser tabs and dark mode."
                            }
                            Button("Open Automation settings") {
                                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                        }.fixedSize()
                    }
                    Divider()
                    row("Open at login") {
                        if login == .requiresApproval {
                            Button("Open System Settings") { SMAppService.openSystemSettingsLoginItems() }
                        } else {
                            Toggle("Open at login", isOn: Binding(get: { login == .enabled }, set: { setLogin($0) }))
                                .labelsHidden().toggleStyle(.switch)
                        }
                    }
                }
                .padding(.horizontal, 12).background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
                .disabled(busy)
                if let message { Text(message) }
            }
            Text("SpaceWalk asks before sending, paying or deleting. Press Esc twice to stop.")
                .font(.callout).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 24).padding(.bottom, 16)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            login = SMAppService.mainApp.status
        }
    }

    private func row<V: View>(_ title: String, _ hint: String? = nil, @ViewBuilder control: () -> V) -> some View {
        HStack {
            VStack(alignment: .leading) {
                Text(title).fontWeight(.medium)
                if let hint { Text(hint).font(.system(size: 12)).foregroundStyle(.secondary) }
            }
            Spacer()
            control()
        }.frame(minHeight: 42)
    }

    private func select(_ choice: DecisionChoice, cap: Int? = nil) {
        busy = true
        message = nil
        Task {
            if !(await settings.apply(choice, key: nil, dailyCapCents: cap ?? settings.dailyCapCents)) {
                message = "Couldn’t save that change. Check the model settings."
            }
            busy = false
        }
    }

    private func setLogin(_ value: Bool) {
        busy = true
        message = nil
        Task {
            do {
                if value { try SMAppService.mainApp.register() }
                else { try await SMAppService.mainApp.unregister() }
            } catch { message = "Couldn’t change Open at login. Check Login Items in System Settings." }
            login = SMAppService.mainApp.status
            busy = false
        }
    }
}
