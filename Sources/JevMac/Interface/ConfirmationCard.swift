import SwiftUI
import struct JevCore.ConfirmationRequest
import enum JevCore.ConfirmationAnswer
import enum JevCore.LockedCategory
import enum JevCore.Mono
import enum JevCore.Transcript

private extension LockedCategory {
    var title: String {
        switch self {
        case .send: "Send"
        case .delete: "Delete"
        case .pay: "Payment"
        case .post: "Post"
        case .sharing: "Sharing"
        case .system: "System change"
        case .shell: "Terminal or script"
        case .highRisk: "High risk"
        }
    }
}

extension ConfirmationRequest.Origin {
    var fromScreen: Bool {
        if case .screen = self { return true }
        return false
    }

    /// Walk raw transcript tokens, preserving whitespace, repeated words and glued domains.
    /// A missing range means the runner supplied the payload itself.
    func verifiedSpan(for preview: String) -> Range<String.Index>? {
        guard case let .userWords(words, span) = self, !preview.isEmpty else { return nil }
        guard let span else {
            return words.utf8.elementsEqual(preview.utf8) ? words.startIndex..<words.endIndex : nil
        }
        let tokens = Transcript.tokens(words)
        guard !span.isEmpty, span.lowerBound >= 0, span.upperBound <= tokens.count else { return nil }
        var end = words.startIndex
        var start = end
        for i in 0..<span.upperBound {
            while end < words.endIndex && words[end].isWhitespace { end = words.index(after: end) }
            if i == span.lowerBound { start = end }
            guard let next = words.index(end, offsetBy: tokens[i].count, limitedBy: words.endIndex) else { return nil }
            end = next
        }
        return words[start..<end].utf8.elementsEqual(preview.utf8) ? start..<end : nil
    }

    func matches(_ preview: String) -> Bool {
        !preview.isEmpty && (fromScreen || verifiedSpan(for: preview) != nil)
    }
}

/// The gate must independently reject expired, stale and already consumed IDs.
@MainActor public protocol ConfirmationCommands {
    func resolve(id: UUID, decision: ConfirmationAnswer)
    func stopAll()
}

/// Create once when the gate issues the request. Reuse across view updates.
@MainActor @Observable public final class ConfirmationCardModel: Identifiable {
    public let id: UUID
    let category: String
    let reason: String
    let approve: String
    let decline: String
    let question: String
    let preview: String
    let origin: ConfirmationRequest.Origin
    private let commands: any ConfirmationCommands
    private let deadline: TimeInterval
    private(set) var decision: ConfirmationAnswer?

    public init(request: ConfirmationRequest, commands: any ConfirmationCommands) {
        category = request.category.title
        reason = request.reason
        approve = request.origin.fromScreen ? "Do it anyway" : "Yes"
        decline = request.origin.fromScreen ? "Don’t do it, continue my task" : "No"
        id = request.id
        switch request.actionKind {
        case .openLink: question = "Open this link in \(request.app)?"
        case .click: question = "Click this in \(request.app)?"
        case .type: question = "Type this in \(request.app)?"
        case .pressReturn: question = "Press Return in \(request.app)?"
        case .chooseMenuItem: question = "Choose this menu item in \(request.app)?"
        case .other: question = "Allow this action in \(request.app)?"
        }
        preview = request.preview
        origin = request.origin
        deadline = request.issuedAt + 30
        self.commands = commands
    }

    func remaining(at now: TimeInterval = Mono.now()) -> Int {
        guard deadline.isFinite else { return 0 }
        return Int(min(30, max(0, ceil(deadline - now))))
    }

    var ticks: [Date] {
        let end = Date.now.addingTimeInterval(deadline.isFinite ? deadline - Mono.now() : 0)
        return (0...30).map { end.addingTimeInterval(Double($0 - 30)) }
    }

    func finish(yes: Bool = false, at now: TimeInterval = Mono.now()) {
        guard decision == nil else { return }
        let result: ConfirmationAnswer = remaining(at: now) == 0 ? .timedOut : (yes && origin.matches(preview) ? .yes : .no)
        decision = result
        commands.resolve(id: id, decision: result)
    }

    func stop() {
        commands.stopAll()
        finish()
    }

    func awaitTimeout() async {
        while decision == nil {
            let delay = deadline - Mono.now()
            guard delay.isFinite, delay > 0 else { break }
            do { try await Task.sleep(for: .seconds(min(30, delay))) }
            catch { return }
        }
        finish()
    }
}

public struct ConfirmationCard: View {
    let request: ConfirmationCardModel

    public init(request: ConfirmationCardModel) { self.request = request }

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
        case let .userWords(words, _):
            if let span = request.origin.verifiedSpan(for: request.preview) {
                let before = String(words[..<span.lowerBound])
                let after = String(words[span.upperBound...])
                Text("Came from: your words “\(before)\(Text(verbatim: request.preview).underline())\(after)”")
            } else {
                Text("Came from: unverified text. Approval is disabled.")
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
            if request.origin.fromScreen { source.fixedSize(horizontal: false, vertical: true) }
            Text(verbatim: request.question).font(.title2.bold())
                .fixedSize(horizontal: false, vertical: true)
            ViewThatFits(in: .vertical) {
                previewText.fixedSize(horizontal: false, vertical: true)
                ScrollView { previewText }
            }
            .frame(maxHeight: 112).fixedSize(horizontal: false, vertical: true).padding(12)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
            if !request.origin.fromScreen { source.fixedSize(horizontal: false, vertical: true) }
            Text("Why: \(request.reason)").fixedSize(horizontal: false, vertical: true)
            Divider()
            if let decision = request.decision {
                switch decision {
                case .yes: Text("Approved once").bold()
                case .no: Text("Denied").bold()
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
    func resolve(id: UUID, decision: ConfirmationAnswer) {}
    func stopAll() {}
}

struct ConfirmationPreviews: PreviewProvider {
    static var previews: some View {
        let text = "Running ten minutes late. Please start without me."
        let request = ConfirmationRequest(category: .send, reason: "Sending cannot be undone.",
            preview: text, origin: .userWords(text: "Text Priya " + text, span: 2..<10), issuedAt: Mono.now(),
            app: "Messages", actionKind: .type)
        return ConfirmationCard(request: ConfirmationCardModel(request: request, commands: SampleConfirmation()))
    }
}
#endif
