import SwiftUI

public enum CardDecision: Equatable {
    case yes, deny, timedOut
}

/// The gate must independently reject expired, stale and already consumed IDs.
@MainActor public protocol ConfirmationCommands {
    func resolve(id: UUID, decision: CardDecision)
    func stopAll()
}

/// Create once when the gate issues the request. Reuse across view updates.
@MainActor @Observable public final class ConfirmationRequest: Identifiable {
    public let id: UUID
    let category: String
    let reason: String
    let typed: Bool
    let question: String
    let preview: String
    let origin: String
    private let commands: any ConfirmationCommands
    private let deadline: ContinuousClock.Instant
    private(set) var decision: CardDecision?

    public init(id: UUID, question: String, preview: String, origin: String,
                issued: ContinuousClock.Instant, commands: any ConfirmationCommands,
                category: String, reason: String, typed: Bool = false) {
        self.category = category
        self.reason = reason
        self.typed = typed
        self.id = id
        self.question = question
        self.preview = preview
        self.origin = origin
        self.deadline = issued + .seconds(30)
        self.commands = commands
    }

    func remaining(at now: ContinuousClock.Instant = .now) -> Int {
        let delta = (deadline - now).components
        return min(30, max(0, Int(delta.seconds) + (delta.attoseconds > 0 ? 1 : 0)))
    }

    func finish(yes: Bool = false, at now: ContinuousClock.Instant = .now) {
        guard decision == nil else { return }
        let result: CardDecision = now >= deadline ? .timedOut : (yes ? .yes : .deny)
        decision = result
        commands.resolve(id: id, decision: result)
    }

    func stop() {
        commands.stopAll()
        finish()
    }

    func awaitTimeout() async {
        do { try await Task.sleep(until: deadline, clock: .continuous) }
        catch { return }
        finish()
    }
}

public struct ConfirmationCard: View {
    let request: ConfirmationRequest

    public init(request: ConfirmationRequest) { self.request = request }

    private var previewText: some View {
        Text(verbatim: request.preview)
            .underline(request.typed)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("SpaceWalk needs your approval", systemImage: "hand.raised.fill")
                    .font(.headline)
                Spacer()
                Button("Stop all", role: .destructive, action: request.stop)
            }
            Text(verbatim: request.category).font(.headline)
                .padding(.horizontal, 9).padding(.vertical, 4)
                .background(.orange.opacity(0.18), in: Capsule())
            Text(verbatim: request.question).font(.title2.bold())
                .fixedSize(horizontal: false, vertical: true)
            ViewThatFits(in: .vertical) {
                previewText.fixedSize(horizontal: false, vertical: true)
                ScrollView { previewText }
            }
            .frame(maxHeight: 112).padding(12)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
            Text("Came from: \(request.origin)").fixedSize(horizontal: false, vertical: true)
            Text("Why: \(request.reason)").fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack {
                if let decision = request.decision {
                    Text(decision == .yes ? "Approval requested" : "Denied").bold()
                } else {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        Label("Denies in \(request.remaining()) s", systemImage: "timer")
                            .monospacedDigit()
                    }
                }
                Spacer()
                Group {
                    Button("No") { request.finish() }.keyboardShortcut(.defaultAction)
                    Button("Yes") { request.finish(yes: true) }
                        .accessibilityHint("Approve this action once")
                }
                .disabled(request.decision != nil)
                .controlSize(.large)
            }
        }
        .padding(20).frame(width: 470, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(.secondary.opacity(0.4)))
        .task { await request.awaitTimeout() }
        .onDisappear { request.finish() }
        .id(request.id)
    }
}

#if DEBUG
struct SampleConfirmation: ConfirmationCommands {
    func resolve(id: UUID, decision: CardDecision) {}
    func stopAll() {}
}

struct ConfirmationPreviews: PreviewProvider {
    static var previews: some View {
        ConfirmationCard(request: ConfirmationRequest(
            id: UUID(), question: "Send this message to Priya?",
            preview: "Running ten minutes late. Please start without me.",
            origin: "Your typed request in SpaceWalk", issued: .now, commands: SampleConfirmation(),
            category: "Send message", reason: "Sending cannot be undone.", typed: true))
    }
}
#endif
