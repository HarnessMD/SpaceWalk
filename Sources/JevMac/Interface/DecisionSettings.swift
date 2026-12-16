import SwiftUI

public enum DecisionChoice: String, CaseIterable, Sendable {
    case eos = "Eos 0.8B"
    case jev = "Jev"
    case luna = "gpt-6-luna"

    var cost: String {
        switch self {
        case .eos: "On this Mac · Free"
        case .jev: "Hosted · About $0.011 per active hour"
        case .luna: "Hosted · About $0.027 per active hour"
        }
    }

    func canApply(key: String, cents: Int) -> Bool {
        self == .eos || (cents > 0 && !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
}

/// The host routes changes through its gate. For hosted choices validate the key,
/// store it in Keychain and set the cap before committing. Never log the key.
/// Return false on rejection or failure, preserving the previous selection.
@MainActor public protocol DecisionSettingsCommands {
    /// Validate against the selected provider only after consent. Do not persist or activate.
    func test(_ choice: DecisionChoice, key: String) async -> Bool
    func apply(_ choice: DecisionChoice, key: String?, dailyCapCents: Int?) async -> Bool
}

public struct DecisionSettings: View {
    @State private var selected: DecisionChoice
    @State private var active: DecisionChoice
    @State private var key = ""
    @State private var cents: String
    @State private var saving = false
    @State private var message = ""
    private let commands: any DecisionSettingsCommands

    public init(active: DecisionChoice = .eos, dailyCapCents: Int? = nil,
                commands: any DecisionSettingsCommands) {
        self.commands = commands
        _selected = State(initialValue: active)
        _active = State(initialValue: active)
        _cents = State(initialValue: dailyCapCents.map(String.init) ?? "")
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Decision model").font(.title.bold())
            Label(active == .eos ? "All decisions run on this Mac" : "\(active.rawValue) · Hosted decisions",
                  systemImage: active == .eos ? "desktopcomputer" : "cloud.fill")
                .padding(8).background((active == .eos ? Color.green : .orange).opacity(0.2),
                                       in: RoundedRectangle(cornerRadius: 8))
            Text("Switches on the next step, no restart.").foregroundStyle(.secondary)
            Picker("Decision model", selection: $selected) {
                ForEach(DecisionChoice.allCases, id: \.self) { choice in
                    Text(choice.rawValue).tag(choice)
                }
            }
            .pickerStyle(.segmented).labelsHidden()
            .onChange(of: selected) { key = ""; message = "" }
            Label(selected.cost, systemImage: selected == .eos ? "desktopcomputer" : "cloud")
                .font(.headline)
            if selected == .eos {
                Text("Eos makes decisions locally. No key or network connection is needed.")
            } else {
                Text("Each step sends screen text, the accessibility tree, your words and custom instructions to \(selected.rawValue).")
                Text("Actual costs vary. If the service fails or times out, SpaceWalk uses Eos for that step and logs the fallback.")
                Grid(alignment: .leading, verticalSpacing: 10) {
                    GridRow {
                        Text("Your key")
                        HStack {
                            SecureField("Provider key", text: $key)
                                .onChange(of: key) { message = "" }
                            Button("Test") {
                                saving = true
                                Task {
                                    let valid = await commands.test(selected, key: key)
                                    message = valid ? "Key verified." : "Key check failed."
                                    saving = false
                                }
                            }
                            .disabled(!selected.canApply(key: key, cents: 1))
                            .accessibilityLabel("Test key with \(selected.rawValue)")
                        }
                    }
                    GridRow {
                        Text("Daily cap")
                        TextField("US cents per day", text: $cents)
                            .accessibilityLabel("Daily cap in US cents")
                    }
                }
                Text("Test sends only the key to this provider. On approval, SpaceWalk checks your key and saves it in Keychain.")
                    .foregroundStyle(.secondary)
            }
            Divider()
            HStack {
                Text(message.isEmpty ? "Review before switching." : message)
                Spacer()
                Button(saving ? "Waiting…" : selected == .eos ? "Use Eos" : "Review hosted use") {
                    save()
                }
                .disabled(!selected.canApply(key: key, cents: Int(cents) ?? 0))
            }
        }
        .disabled(saving)
        .onDisappear { key = "" }
        .fixedSize(horizontal: false, vertical: true)
        .padding(24).frame(width: 500, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: 18))
    }

    private func save() {
        guard !saving, selected.canApply(key: key, cents: Int(cents) ?? 0) else { return }
        saving = true
        let choice = selected
        let secret = choice == .eos ? nil : key
        let cap = choice == .eos ? nil : Int(cents)
        key = ""
        Task {
            if await commands.apply(choice, key: secret, dailyCapCents: cap) {
                active = choice
                message = "Saved for the next step."
            } else {
                message = "No change. Check your settings."
            }
            saving = false
        }
    }
}

#if DEBUG
struct SampleSettings: DecisionSettingsCommands {
    func test(_ choice: DecisionChoice, key: String) async -> Bool { false }
    func apply(_ choice: DecisionChoice, key: String?, dailyCapCents: Int?) async -> Bool { false }
}

struct DecisionSettingsPreviews: PreviewProvider {
    static var previews: some View {
        VStack {
            DecisionSettings(commands: SampleSettings())
            DecisionSettings(active: .jev, dailyCapCents: 300, commands: SampleSettings())
        }.padding()
    }
}
#endif
