import SwiftUI

public enum RequestOrigin: Equatable {
    /// The optional range counts Characters in the original, unmodified request.
    case user(words: String, span: Range<Int>?)
    case screen(app: String)

    var fromScreen: Bool {
        if case .screen = self { return true }
        return false
    }

    func matches(_ preview: String) -> Bool {
        guard case let .user(words, .some(span)) = self else { return true }
        guard !span.isEmpty, span.lowerBound >= 0, span.upperBound <= words.count else { return false }
        return words.dropFirst(span.lowerBound).prefix(span.count).utf8.elementsEqual(preview.utf8)
    }
}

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
    let approve: String
    let decline: String
    let question: String
    let preview: String
    let origin: RequestOrigin
    private let commands: any ConfirmationCommands
    private let deadline: ContinuousClock.Instant
    private(set) var decision: CardDecision?

    public init(id: UUID, question: String, preview: String, origin: RequestOrigin,
                issued: ContinuousClock.Instant, commands: any ConfirmationCommands,
                category: String, reason: String, approve: String = "Yes", decline: String = "No") {
        self.category = category
        self.reason = reason
        self.approve = origin.fromScreen ? "Do it anyway" : approve
        self.decline = origin.fromScreen ? "Don’t do it, continue my task" : decline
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

    var ticks: [Date] {
        let end = Date.now.addingTimeInterval(TimeInterval((deadline - ContinuousClock.now) / .seconds(1)))
        return (0...30).map { end.addingTimeInterval(Double($0 - 30)) }
    }

    func finish(yes: Bool = false, at now: ContinuousClock.Instant = .now) {
        guard decision == nil else { return }
        let result: CardDecision = now >= deadline ? .timedOut : (yes && origin.matches(preview) ? .yes : .deny)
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
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var source: some View {
        switch request.origin {
        case .screen(let app):
            VStack(alignment: .leading, spacing: 5) {
                Label("This came from text on the screen, not from you", systemImage: "exclamationmark.triangle.fill")
                    .fontWeight(.semibold)
                Text("Came from: screen text in \(app)")
            }
            .padding(10).background(.orange.opacity(0.24), in: RoundedRectangle(cornerRadius: 8))
        case let .user(words, span):
            if !request.origin.matches(request.preview) {
                Text("Came from: unverified text. Approval is disabled.")
            } else if let span {
                let before = String(words.prefix(span.lowerBound))
                let after = String(words.dropFirst(span.upperBound))
                Text("Came from: your words “\(before)\(Text(verbatim: request.preview).underline())\(after)”")
            } else {
                Text("Came from: your words “\(words)”")
            }
        }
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
            source.fixedSize(horizontal: false, vertical: true)
            Text("Why: \(request.reason)").fixedSize(horizontal: false, vertical: true)
            Divider()
            if let decision = request.decision {
                switch decision {
                case .yes: Text("Approved once").bold()
                case .deny: Text("Denied").bold()
                case .timedOut: Text("Timed out · Action cancelled").bold()
                }
            } else {
                TimelineView(.explicit(request.ticks)) { _ in
                    Label("Denies in \(request.remaining()) s", systemImage: "timer").monospacedDigit()
                }
                HStack {
                    Spacer()
                    Button(request.decline) { request.finish() }.keyboardShortcut(.defaultAction)
                    Button(request.approve) { request.finish(yes: true) }
                        .accessibilityHint("Approve this action once")
                        .disabled(!request.origin.matches(request.preview))
                }.controlSize(.large)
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
            origin: .user(words: "Text Priya Running ten minutes late. Please start without me.", span: 11..<61), issued: .now, commands: SampleConfirmation(),
            category: "Send message", reason: "Sending cannot be undone.", approve: "Yes, send", decline: "Don’t send"))
    }
}
#endif
