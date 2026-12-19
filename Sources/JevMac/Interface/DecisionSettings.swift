import SwiftUI
import class JevCore.HostedCostTracker
import struct JevCore.HardModels
import enum JevCore.LiveBrainSettings
import class JevCore.VoiceTape
import enum JevCore.DeciderBackendID

public enum DecisionChoice: String, CaseIterable, Sendable {
    case eos = "Eos 0.8B"
    case jev = "Jev"
    case luna = "gpt-6-luna"
    case gemini = "Gemini Decision 2"

    /// Match Decider.name from JevCore. Display labels are not backend identifiers.
    public var deciderName: String {
        switch self {
        case .eos: "eos-0.8b"
        case .jev: "jev"
        case .luna: "gpt-6-luna"
        case .gemini: "gemini-decision-2"
        }
    }

    public init?(deciderName: String) {
        guard let choice = Self.allCases.first(where: { $0.deciderName == deciderName }) else { return nil }
        self = choice
    }

    var provider: String {
        switch self {
        case .eos: "Local"
        case .jev: "TypeSafe"
        case .luna: "OpenAI"
        case .gemini: "Google"
        }
    }

    static func cents(_ input: String) -> Int? {
        let parts = input.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2, let whole = parts.first, !whole.isEmpty,
              parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } }) else { return nil }
        let fraction = parts.count == 2 ? String(parts[1]) : ""
        guard fraction.count <= 2, let amount = Int(String(whole) + fraction + String(repeating: "0", count: 2 - fraction.count)),
              amount > 0 else { return nil }
        return amount
    }

    var cost: String {
        switch self {
        case .eos: "Local first · Hard requests use your key"
        case .jev: "Hosted · Uses your key"
        case .luna, .gemini: "Hosted · Estimated $0.027 per active hour"
        }
    }

    func canApply(key: String, cents: Int) -> Bool {
        self == .eos || (cents > 0 && !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
}

/// No credential is kept in view state for identifying an outstanding check.
struct KeyCheck: Equatable {
    let id = UUID()
    let choice: DecisionChoice

    func isCurrent(_ current: KeyCheck?, selected: DecisionChoice) -> Bool {
        self == current && choice == selected
    }
}

/// The host routes changes through its gate. For hosted choices validate the key,
/// store it in Keychain and set the cap before committing. Never log the key.
/// A nil hosted key means reuse the known Keychain entry for that provider.
/// Return false on rejection or failure, preserving the previous selection.
@MainActor public protocol DecisionSettingsCommands {
    /// Validate against the selected provider only after consent. Do not persist or activate.
    func test(_ choice: DecisionChoice, key: String) async -> Bool
    func apply(_ choice: DecisionChoice, key: String?, dailyCapCents: Int?) async -> Bool
    /// Delete only this provider's Keychain item. Reject deletion if it became active again.
    /// Applying Eos alone must preserve every stored key.
    func removeKey(_ choice: DecisionChoice) async -> Bool
}

@MainActor @Observable final class StoredKeys {
    var active: DecisionChoice
    var saved: Set<DecisionChoice>
    var removable: [DecisionChoice] {
        DecisionChoice.allCases.filter { $0 != .eos && saved.contains($0) }
    }

    init(active: DecisionChoice, saved: Set<DecisionChoice>) {
        self.active = active
        self.saved = saved
    }

    func remove(_ choice: DecisionChoice, using host: any DecisionSettingsCommands) async -> Bool {
        guard removable.contains(choice) else { return false }
        if active == choice {
            guard await host.apply(.eos, key: nil, dailyCapCents: nil) else { return false }
            active = .eos
        }
        guard await host.removeKey(choice) else { return false }
        saved.remove(choice)
        return true
    }
}

struct KeyRemovalDialog: View {
    let choice: DecisionChoice
    let inUse: Bool
    let cancel: () -> Void
    let remove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Remove your \(choice.rawValue) key?", systemImage: "key").font(.title2.bold())
            Text(inUse
                ? "SpaceWalk will switch to Eos, then delete the \(choice.rawValue) key from this Mac’s Keychain."
                : "This deletes the \(choice.rawValue) key from this Mac’s Keychain. Other saved keys stay.")
            Text("To use \(choice.rawValue) again, you’ll need to paste the key again.")
            HStack {
                Spacer()
                Button("Remove key", role: .destructive, action: remove)
                    .accessibilityLabel("Remove key for \(choice.rawValue)")
                Button("Cancel", role: .cancel, action: cancel).keyboardShortcut(.defaultAction)
            }
        }
        .onExitCommand(perform: cancel)
        .padding(22).frame(width: 400, alignment: .leading)
        .background(.background)
    }
}

public struct DecisionSettings: View {
    @State private var selected: DecisionChoice
    @State private var keys: StoredKeys
    private var active: DecisionChoice { keys.active }
    @State private var key = ""
    @State private var dollars: String
    @State private var pendingRemoval: DecisionChoice?
    @State private var advanced = false
    @State private var replacing = false
    private let fallback: String?
    private var reuse: Bool { keys.saved.contains(selected) && !replacing }
    @State private var savedCap: Int
    private var unchanged: Bool {
        selected == active && (selected == .eos || (reuse && DecisionChoice.cents(dollars) == savedCap))
    }
    private var actionTitle: String {
        if saving { return "Waiting…" }
        if unchanged { return "In use" }
        if selected == .eos { return "Use Eos" }
        if selected == active && reuse { return "Save cap" }
        return reuse ? "Use \(selected.rawValue)" : "Save & use \(selected.rawValue)"
    }
    private var valid: Bool {
        if unchanged { return false }
        if selected == .eos { return active != .eos }
        guard let cap = DecisionChoice.cents(dollars) else { return false }
        return reuse || selected.canApply(key: key, cents: cap)
    }
    @State private var saving = false
    @State private var check: KeyCheck?
    @State private var testTask: Task<Void, Never>?
    @State private var message = ""
    private let commands: any DecisionSettingsCommands

    public init(active: DecisionChoice = .eos, initialSelection: DecisionChoice? = nil,
                dailyCapCents: Int? = nil, saved: Set<DecisionChoice> = [], fallback: String? = nil,
                commands: any DecisionSettingsCommands) {
        self.fallback = fallback
        _keys = State(initialValue: StoredKeys(active: active, saved: saved))
        self.commands = commands
        _selected = State(initialValue: initialSelection ?? active)
        let cap = dailyCapCents ?? HostedCostTracker.defaultDailyCapCents
        _savedCap = State(initialValue: cap)
        _dollars = State(initialValue: "\(cap / 100)." + String(format: "%02d", cap % 100))
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Decision model").font(.title.bold())
                Spacer()
                Button("Advanced") { advanced = true }.sheet(isPresented: $advanced) { HardSettings() }
            }
            Label(active == .eos ? "Local first" : "\(active.rawValue) · Hosted decisions",
                  systemImage: active == .eos ? "desktopcomputer" : "cloud.fill")
                .padding(8).background((active == .eos ? Color.green : .orange).opacity(0.2),
                                       in: RoundedRectangle(cornerRadius: 8))
            Text("Switches on the next step, no restart.").foregroundStyle(.secondary)
            Text("Writing and complex or failed requests use a saved Google or OpenAI key, even with local decisions. Writing sends your instructions, text you ask to transform and, for Mail or Messages replies, up to 2,000 characters from the message you’re answering. Planning shares your request, step history and visible window text. Advanced controls screenshots.")
                .font(.callout).foregroundStyle(.secondary)
            if let fallback, active != .eos {
                Label(fallback, systemImage: "exclamationmark.triangle")
            }
            HStack(spacing: 6) {
                ForEach(DecisionChoice.allCases, id: \.self) { choice in
                    Button { selected = choice } label: {
                        VStack(spacing: 3) {
                            Text(choice.rawValue).bold()
                            Text(choice.provider).font(.callout)
                        }.frame(maxWidth: .infinity).padding(.vertical, 8)
                            .background(selected == choice ? Color.indigo.opacity(0.16) : .clear,
                                        in: RoundedRectangle(cornerRadius: 9))
                            .overlay(RoundedRectangle(cornerRadius: 9)
                                .strokeBorder(selected == choice ? Color.indigo : Color.secondary.opacity(0.4),
                                              lineWidth: selected == choice ? 2 : 1))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected == choice ? .isSelected : [])
                }
            }
            .onChange(of: selected) {
                cancelTest()
                key = ""
                replacing = false
                message = ""
            }
            if selected != active { Text("Not switched yet. \(active.rawValue) still decides.") }
            Label(selected.cost, systemImage: selected == .eos ? "desktopcomputer" : "cloud")
                .font(.headline)
            if selected == .eos {
                Text("Eos makes decisions locally. No key or network connection is needed.")
            } else {
                hosted
            }
            if selected == .eos && !keys.removable.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Saved keys").font(.headline)
                    Text("Kept on this Mac so you can switch back.")
                    ForEach(keys.removable, id: \.self) { choice in
                        HStack {
                            Label(choice.rawValue, systemImage: "key")
                            Spacer()
                            removeButton(choice)
                        }
                    }
                }
            }
            Divider()
            HStack {
                Text(message.isEmpty ? "Review before switching." : message)
                Spacer()
                Button(actionTitle) {
                    save()
                }
                .disabled(!valid || check != nil)
            }
        }
        .disabled(saving)
        .sheet(isPresented: Binding(
            get: { pendingRemoval != nil },
            set: { if !$0 { pendingRemoval = nil } }
        )) {
            if let choice = pendingRemoval {
                KeyRemovalDialog(choice: choice, inUse: choice == active, cancel: {
                    pendingRemoval = nil
                }, remove: {
                    pendingRemoval = nil
                    remove(choice)
                })
            }
        }
        .onChange(of: key) { if !saving { cancelTest(); message = "" } }
        .onDisappear { cancelTest(); key = "" }
        .fixedSize(horizontal: false, vertical: true)
        .padding(24).frame(width: 560, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: 18))
    }

    private func removeButton(_ choice: DecisionChoice) -> some View {
        Button("Remove key", role: .destructive) { pendingRemoval = choice }
            .accessibilityLabel("Remove key for \(choice.rawValue)")
    }

    @ViewBuilder private var hosted: some View {
        Text("Each step sends \(selected.provider) your words, your custom instructions, and the text and button names in the window SpaceWalk sees. No pictures.")
        if selected == .gemini {
            Text("With a free Google key, Google may use what SpaceWalk sends it, including your words, your voice and the text on your screen, to improve its products. SpaceWalk can’t tell a free key from a paid one. To avoid this, use a key from a Google project with billing turned on.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        Text("Costs vary. If the service fails or times out, Eos takes that step and SpaceWalk logs the fallback.")
        HStack {
            if reuse {
                Label("Key saved in Keychain", systemImage: "key")
                Spacer()
                Button("Replace") { replacing = true }
                removeButton(selected)
            } else {
                Text("\(selected.provider) key")
                SecureField("Enter key", text: $key)
                    .textFieldStyle(.plain)
                    .padding(6).background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                    .accessibilityLabel("\(selected.provider) key")
                Button(check == nil ? "Test" : "Testing…", action: testKey)
                    .disabled(check != nil || !selected.canApply(key: key, cents: 1))
                .accessibilityLabel("Test key with \(selected.provider)")
            }
        }
        if replacing && keys.saved.contains(selected) { removeButton(selected) }
        HStack {
            Text("Daily cap · US $")
            TextField("5.00", text: $dollars).textFieldStyle(.plain)
                .padding(6).frame(width: 88).background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                .accessibilityLabel("Daily cap in US dollars")
            ForEach(["1.00", "3.00", "5.00"], id: \.self) { preset in
                Button("$" + preset) { dollars = preset }
            }
        }
        if DecisionChoice.cents(dollars) == nil {
            Text("Enter a positive dollar amount with up to two decimal places.")
        }
        if !reuse {
            Text("Test checks only the key. Saving validates the key with \(selected.provider) and stores it in Keychain.")
                .foregroundStyle(.secondary)
        }
    }

    private func cancelTest() {
        check = nil
        testTask?.cancel()
        testTask = nil
    }

    private func testKey() {
        guard check == nil, !saving, selected.canApply(key: key, cents: 1) else { return }
        let request = KeyCheck(choice: selected)
        check = request
        message = ""
        testTask = Task { [key] in
            guard !Task.isCancelled, request.isCurrent(check, selected: selected) else { return }
            let verified = await commands.test(request.choice, key: key)
            guard !Task.isCancelled, request.isCurrent(check, selected: selected), self.key == key else { return }
            message = verified ? "Key verified." : "Unable to verify the key. Check the key and connection. Nothing saved."
            check = nil
            testTask = nil
        }
    }

    private func remove(_ choice: DecisionChoice) {
        guard !saving else { return }
        cancelTest()
        saving = true
        if selected == choice {
            key = ""
            replacing = false
        }
        Task {
            let wasActive = choice == active
            let removed = await keys.remove(choice, using: commands)
            if removed {
                message = "\(choice.rawValue) key removed."
            } else if wasActive && active == .eos {
                message = "Switched to Eos, but the \(choice.rawValue) key wasn’t removed. Try again."
            } else {
                message = "Key not removed. Try again."
            }
            saving = false
        }
    }

    private func save() {
        guard !saving, check == nil, valid else { return }
        saving = true
        let choice = selected
        let secret = choice == .eos || reuse ? nil : key
        let cap = choice == .eos ? nil : DecisionChoice.cents(dollars)
        key = ""
        Task {
            if await commands.apply(choice, key: secret, dailyCapCents: cap) {
                if choice != .eos { keys.saved.insert(choice) }
                replacing = false
                if let cap { savedCap = cap }
                keys.active = choice
                message = "Saved for the next step."
            } else {
                message = "Change not approved or validation failed. Nothing saved."
            }
            saving = false
        }
    }
}

#if DEBUG
struct SampleSettings: DecisionSettingsCommands {
    func removeKey(_ choice: DecisionChoice) async -> Bool { false }
    func test(_ choice: DecisionChoice, key: String) async -> Bool { false }
    func apply(_ choice: DecisionChoice, key: String?, dailyCapCents: Int?) async -> Bool { false }
}

struct DecisionSettingsPreviews: PreviewProvider {
    static var previews: some View {
        VStack {
            DecisionSettings(commands: SampleSettings())
            DecisionSettings(active: .jev, dailyCapCents: 300, saved: [.jev], commands: SampleSettings())
        }.padding()
    }
}
#endif

private struct HardSettings: View {
    @Environment(\.dismiss) private var dismiss
    @State private var table = try? HardModels.load()
    @State private var provider = UserDefaults.standard.string(forKey: HardModels.provider) ?? ""
    @State private var vision = LiveBrainSettings.vision
    @State private var live = LiveBrainSettings.isOn

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Advanced").font(.title2.bold())
            Text("Simple commands run on this Mac. Live brain handles other requests and failed steps. Your provider receives your words, recent results, open app names, open tab titles, selected text, window title, controls and screen text.")
            Picker("Provider", selection: $provider) {
                Text("Current provider or fastest available").tag("")
                Text("OpenAI").tag(DeciderBackendID.gpt6Luna.rawValue)
                Text("Gemini").tag(DeciderBackendID.geminiDecision2.rawValue)
            }
            Toggle("Vision · Include a picture of the active window", isOn: $vision)
            Toggle("Live brain · One live model carries the request through, and hears what you say while you hold the talk key", isOn: $live)
            Text("With a free Google key, Google may use what SpaceWalk sends it, including your words, your voice and the text on your screen, to improve its products. SpaceWalk can’t tell a free key from a paid one. To avoid this, use a key from a Google project with billing turned on.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let models = Binding($table) {
                Grid(alignment: .leading) {
                    GridRow { Text("Provider"); Text("First attempt"); Text("Escalation") }
                    GridRow {
                        Text("OpenAI")
                        TextField("Model", text: models.openAI.hard)
                        TextField("Model", text: models.openAI.escalation)
                    }
                    GridRow {
                        Text("Gemini")
                        TextField("Model", text: models.gemini.hard)
                        TextField("Model", text: models.gemini.escalation)
                    }
                }
            } else { Text("The model list couldn’t be loaded.") }
            HStack {
                Button("Restore defaults") { table = try? HardModels.load(defaults: true); provider = ""; vision = true; live = true }
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") {
                    guard let table, table.valid, let data = try? JSONEncoder().encode(table) else { return }
                    UserDefaults.standard.set(data, forKey: HardModels.overrides)
                    UserDefaults.standard.set(provider, forKey: HardModels.provider)
                    UserDefaults.standard.set(vision, forKey: HardModels.vision)
                    UserDefaults.standard.set(live, forKey: LiveBrainSettings.enabled)
                    if !live { VoiceTape.microphone.clear() }
                    dismiss()
                }.disabled(table?.valid != true)
            }
        }.padding(22).frame(width: 580)
    }
}
