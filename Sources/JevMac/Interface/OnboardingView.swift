import ServiceManagement
import SwiftUI

/// The gate owns permission state and polling. The host owns the window, the
/// setup-complete flag and starting the local model after an explicit choice.
@MainActor
public struct OnboardingView: View {
    @ObservedObject private var gate: PermissionGate
    private let settings: DecisionSettingsHost
    private let permissionsOnly: Bool
    private let onFinish: () -> Void
    @State private var always = false
    @State private var login = true
    @State private var reviewing = false
    @State private var requesting = false
    @State private var advance = false
    @State private var prompt: Task<Void, Never>?

    public init(gate: PermissionGate, settings: DecisionSettingsHost,
                permissionsOnly: Bool = false, onFinish: @escaping () -> Void) {
        self.gate = gate
        self.settings = settings
        self.permissionsOnly = permissionsOnly
        self.onFinish = onFinish
    }

    public var body: some View {
        Group {
            if !gate.isOpen || permissionsOnly || reviewing {
                PermissionPage(missing: gate.missing, asked: gate.asked,
                               reopen: gate.mayNeedReopen, returning: permissionsOnly,
                               requesting: requesting, proceed: proceed, restart: gate.reopen)
            } else {
                ModelPage(settings: settings, always: $always, login: $login, cap: settings.dailyCapCents,
                          back: { reviewing = true }, finish: {
                    gate.refresh()
                    guard gate.isOpen else { return }
                    HandsFree.setup(always: always)
                    if login && SMAppService.mainApp.status == .notRegistered {
                        try? SMAppService.mainApp.register()
                    }
                    onFinish()
                })
            }
        }
        .onDisappear { advance = false; prompt?.cancel() }
        .onChange(of: gate.missing) {
            reviewing = false
            if gate.isOpen {
                advance = false
                if permissionsOnly { onFinish() }
            } else if advance && !requesting { proceed() }
        }
    }

    private func proceed() {
        guard !requesting else { return }
        guard let first = gate.step else {
            if permissionsOnly { onFinish() } else { reviewing = false }
            return
        }
        advance = true
        requesting = true
        prompt = Task { @MainActor in
            defer { requesting = false }
            var current: AppPermission? = first
            // A denial stops the sequence. An external grant resumes it via
            // the change observer. Never loop on an unanswered prompt.
            while let permission = current, !Task.isCancelled {
                await gate.request(permission)
                guard gate.step != permission else { break }
                current = gate.step
            }
        }
    }
}

private struct SetupScreen<Content: View, Footer: View>: View {
    let title: String
    @ViewBuilder var content: () -> Content
    @ViewBuilder var footer: () -> Footer
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 20, weight: .semibold)).accessibilityAddTraits(.isHeader)
            content()
            Spacer(minLength: 0)
            HStack(spacing: 8) { footer() }
                .controlSize(.large).frame(height: 32)
        }
        .padding(.horizontal, 24).padding(.top, 38).padding(.bottom, 20)
        .frame(width: 480, height: 410, alignment: .topLeading)
        .background(.background)
        .ignoresSafeArea()
    }
}

private struct PermissionPage: View {
    let missing: [AppPermission]
    let asked: Set<AppPermission>
    let reopen: Bool
    let returning: Bool
    let requesting: Bool
    let proceed: () -> Void
    let restart: () -> Void

    private func reason(_ permission: AppPermission, waiting: Bool) -> String {
        if waiting && !requesting {
            return permission == .screenRecording
                ? "Turn it on in the list. No tick? Reopen SpaceWalk."
                : "Turn on SpaceWalk in the list."
        }
        switch permission {
        case .microphone: return "To hear you"
        case .speech: return "To turn your voice into words, on this Mac"
        case .accessibility: return "To click and type for you"
        case .screenRecording: return "To see what’s on the screen"
        }
    }

    private var button: String {
        guard let first = missing.first else { return "Continue" }
        if returning || asked.contains(first) { return "Open System Settings" }
        return asked.isEmpty && !returning ? "Allow all four" : "Continue"
    }

    private var heading: String {
        guard returning else { return "Say it, and your Mac does it" }
        switch missing.count {
        case 0: return "All four are on"
        case 1: return "One permission is off"
        default: return "\(missing.count) permissions are off"
        }
    }

    private var explanation: String {
        guard returning else { return "It listens, then clicks and types for you. That takes four permissions." }
        switch missing.count {
        case 0: return "SpaceWalk can carry on."
        case 1: return "SpaceWalk needs all four. It carries on by itself once this is back."
        default: return "SpaceWalk needs all four. It carries on by itself once they’re back."
        }
    }

    var body: some View {
        SetupScreen(title: heading) {
            Text(explanation)
                .foregroundStyle(.secondary).font(.system(size: 13))
            VStack(spacing: 0) {
                ForEach(AppPermission.allCases) { permission in
                    let granted = !missing.contains(permission)
                    let waiting = missing.first == permission && asked.contains(permission)
                    HStack(spacing: 10) {
                        Image(systemName: granted ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(granted ? Color.green : Color.secondary)
                            .font(.system(size: 17))
                            .accessibilityLabel(granted ? "Allowed" : "Required")
                        VStack(alignment: .leading, spacing: 1) {
                            Text(permission.title).fontWeight(.medium)
                            Text(reason(permission, waiting: waiting))
                                .font(.system(size: 12)).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        if waiting { Text("Waiting").font(.callout).foregroundStyle(.secondary) }
                    }
                    .frame(height: 44)
                    .accessibilityElement(children: .combine)
                    if permission != .screenRecording { Divider() }
                }
            }
            .padding(.horizontal, 10)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
        } footer: {
            if reopen {
                Button("Open System Settings", action: proceed).buttonStyle(.link).disabled(requesting)
                Spacer()
                Button("Reopen SpaceWalk", action: restart).buttonStyle(.borderedProminent)
            } else {
                if !returning {
                    Text(missing.isEmpty ? "All four are on." : "macOS asks about each one.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button(button, action: proceed).buttonStyle(.borderedProminent)
                    .disabled(requesting)
            }
        }
    }
}

private struct ModelPage: View {
    let settings: any DecisionSettingsCommands
    @Binding var always: Bool
    @Binding var login: Bool
    let cap: Int
    let back: () -> Void
    let finish: () -> Void
    @State private var hosted = true
    @State private var model: DecisionChoice = .luna
    @State private var key = ""
    @State private var checking = false
    @State private var validationID = UUID()
    @State private var valid = false
    @State private var error: String?
    @State private var saving = false

    var body: some View {
        SetupScreen(title: "Pick how it thinks") {
            HStack {
                option(true, model.rawValue, "Faster", "Uses your key.")
                Button(model == .luna ? "Use Jev" : "Use gpt-6-luna") {
                    validationID = UUID()
                    key = ""
                    checking = false
                    valid = false
                    error = nil
                    model = model == .luna ? .jev : .luna
                    hosted = true
                }.buttonStyle(.link)
            }
            option(false, "On this Mac", "Slower", "Free, no key. Downloads about 1.4 GB once.")
            if hosted {
                HStack {
                    SecureField("", text: Binding(get: { key }, set: {
                        key = $0
                        valid = false
                        validationID = UUID()
                        error = nil
                    }))
                    .textFieldStyle(.plain)
                    .foregroundStyle(.primary)
                    .overlay(alignment: .leading) {
                        if key.isEmpty {
                            Text("Paste your \(model.provider) API key").foregroundStyle(.secondary)
                                .allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
                    .padding(.horizontal, 8).frame(height: 28)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor)))
                    .privacySensitive().accessibilityLabel("\(model.provider) API key")
                    if key.isEmpty, let url = URL(string: model == .luna ? "https://platform.openai.com/api-keys" : "https://typesafe.ai") {
                        Link("Get a key", destination: url)
                    }
                    if checking { ProgressView().controlSize(.small).accessibilityLabel("Checking key") }
                    if valid { Label("Key works", systemImage: "checkmark.circle.fill") }
                }
                Text("Pasting checks your key with \(model.provider). Continue saves it in Keychain. Your requests and the text in the window it’s using go to \(model == .jev ? "TypeSafe, Jev’s maker" : "OpenAI"). With an OpenAI or Gemini key, Live brain handles requests beyond simple Mac commands. It shares open app names, open tab titles, selected text, the active window picture and what you say while holding the talk key. Turn off Vision or Live brain in Settings. Other talk stays on this Mac.")
                    .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("The model runs here. The first start can take a few minutes.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack(spacing: 24) {
                Toggle("Always on", isOn: $always)
                    .help("Keep listening and reading the screen for requests.")
                Toggle("Open at login", isOn: $login)
            }.toggleStyle(.switch).controlSize(.small).disabled(saving)
            if let error { Text(error).font(.callout).foregroundStyle(.primary) }
        } footer: {
            Button("Back", action: back)
            Spacer()
            Text("Esc twice stops it.").font(.callout)
                .accessibilityLabel("Press Escape twice to stop SpaceWalk.")
            Spacer()
            Button(hosted ? "Continue" : "Download and continue", action: save)
                .buttonStyle(.borderedProminent)
                .disabled(hosted && (!valid || checking || cap <= 0))
        }
        .disabled(saving)
        .task(id: validationID) {
            let revision = validationID
            // Read with the key: switching the model must never send one provider's key to another.
            let candidate = key.trimmingCharacters(in: .whitespacesAndNewlines), choice = model
            checking = false
            guard hosted, !candidate.isEmpty else { return }
            do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
            checking = true
            let ok = await settings.test(choice, key: candidate)
            guard !Task.isCancelled, revision == validationID, hosted else { return }
            checking = false
            valid = ok
            if !ok { error = "Couldn’t verify the key. Check it or use this Mac." }
        }
        .onDisappear { key = ""; valid = false }
    }

    private func option(_ value: Bool, _ title: String, _ speed: String, _ detail: String) -> some View {
        Button {
            guard hosted != value else { return }
            hosted = value
            validationID = UUID()
            key = ""
            valid = false
            error = nil
        } label: {
            HStack {
                Image(systemName: hosted == value ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(hosted == value ? Color.accentColor : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    HStack { Text(title).bold(); Text(speed).foregroundStyle(.secondary) }
                    Text(detail).font(.system(size: 12)).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 10).frame(height: 49)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(hosted == value ? Color.accentColor : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(hosted == value ? .isSelected : [])
    }

    private func save() {
        guard !saving, !hosted || (valid && !checking && cap > 0) else { return }
        saving = true
        Task { @MainActor in
            let ok = await settings.apply(hosted ? model : .eos,
                                          key: hosted ? key.trimmingCharacters(in: .whitespacesAndNewlines) : nil,
                                          dailyCapCents: hosted ? cap : nil)
            saving = false
            if ok { key = ""; finish() }
            else { error = "Couldn’t save the choice. Try again." }
        }
    }
}
