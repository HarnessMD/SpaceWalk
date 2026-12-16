import SwiftUI

public enum DecisionChoice: String, CaseIterable, Sendable {
    case eos = "Eos 0.8B"
    case jev = "Jev"
    case luna = "gpt-6-luna"

    /// Match Decider.name from JevCore. Display labels are not backend identifiers.
    public var deciderName: String {
        switch self {
        case .eos: "eos-0.8b"
        case .jev: "jev"
        case .luna: "gpt-6-luna"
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
        case .eos: "On this Mac · Free"
        case .jev: "Hosted · Estimated $0.011 per active hour"
        case .luna: "Hosted · Estimated $0.027 per active hour"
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
}

public struct DecisionSettings: View {
    @State private var selected: DecisionChoice
    @State private var active: DecisionChoice
    @State private var key = ""
    @State private var dollars: String
    @State private var saved: Set<DecisionChoice>
    @State private var replacing = false
    private let fallback: String?
    private var reuse: Bool { saved.contains(selected) && !replacing }
    private var valid: Bool {
        if selected == .eos { return active != .eos }
        guard let cap = DecisionChoice.cents(dollars) else { return false }
        return reuse || selected.canApply(key: key, cents: cap)
    }
    @State private var saving = false
    @State private var check: KeyCheck?
    @State private var testTask: Task<Void, Never>?
    @State private var message = ""
    private let commands: any DecisionSettingsCommands

    public init(active: DecisionChoice = .eos, dailyCapCents: Int? = nil,
                saved: Set<DecisionChoice> = [], fallback: String? = nil, commands: any DecisionSettingsCommands) {
        self.fallback = fallback
        _saved = State(initialValue: saved)
        self.commands = commands
        _selected = State(initialValue: active)
        _active = State(initialValue: active)
        let cap = dailyCapCents ?? 50
        _dollars = State(initialValue: "\(cap / 100)." + String(format: "%02d", cap % 100))
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Decision model").font(.title.bold())
            Label(active == .eos ? "All decisions run on this Mac" : "\(active.rawValue) · Hosted decisions",
                  systemImage: active == .eos ? "desktopcomputer" : "cloud.fill")
                .padding(8).background((active == .eos ? Color.green : .orange).opacity(0.2),
                                       in: RoundedRectangle(cornerRadius: 8))
            Text("Switches on the next step, no restart.").foregroundStyle(.secondary)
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
            Divider()
            HStack {
                Text(message.isEmpty ? "Review before switching." : message)
                Spacer()
                Button(saving ? "Waiting…" : selected == .eos ? (active == .eos ? "In use" : "Use Eos") : "Review hosted use") {
                    save()
                }
                .disabled(!valid || check != nil)
            }
        }
        .disabled(saving)
        .onChange(of: key) { if !saving { cancelTest(); message = "" } }
        .onDisappear { cancelTest(); key = "" }
        .fixedSize(horizontal: false, vertical: true)
        .padding(24).frame(width: 500, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: 18))
    }

    @ViewBuilder private var hosted: some View {
        Text("Each step sends \(selected.provider) your words, your custom instructions, and the text and button names in the window SpaceWalk sees. No pictures.")
        Text("Costs vary. If the service fails or times out, Eos takes that step and SpaceWalk logs the fallback.")
        HStack {
            if reuse {
                Label("Key saved in Keychain", systemImage: "key")
                Spacer()
                Button("Replace") { replacing = true }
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
        HStack {
            Text("Daily cap · US $")
            TextField("0.50", text: $dollars).textFieldStyle(.plain)
                .padding(6).frame(width: 88).background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                .accessibilityLabel("Daily cap in US dollars")
            ForEach(["0.50", "1.00", "3.00"], id: \.self) { preset in
                Button("$" + preset) { dollars = preset }
            }
        }
        if DecisionChoice.cents(dollars) == nil {
            Text("Enter a positive dollar amount with up to two decimal places.")
        }
        if !reuse {
            Text("Test sends only the key. After approval SpaceWalk checks the key and saves it in Keychain.")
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

    private func save() {
        guard !saving, check == nil, valid else { return }
        saving = true
        let choice = selected
        let secret = choice == .eos || reuse ? nil : key
        let cap = choice == .eos ? nil : DecisionChoice.cents(dollars)
        key = ""
        Task {
            if await commands.apply(choice, key: secret, dailyCapCents: cap) {
                if choice != .eos { saved.insert(choice) }
                replacing = false
                active = choice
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
