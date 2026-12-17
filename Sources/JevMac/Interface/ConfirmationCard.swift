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
        case .unsure: "Not sure"
        }
    }
}

extension ConfirmationRequest.Origin {
    var fromScreen: Bool {
        if case .screen = self { return true }
        return false
    }

    /// Walk raw transcript tokens, preserving whitespace, repeated words and glued domains.
    func verifiedSpan(for preview: String) -> Range<String.Index>? {
        guard case let .userWords(words, span) = self, !preview.isEmpty else { return nil }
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
    let mayMovePointer: Bool
    private let commands: any ConfirmationCommands
    private let timeout: TimeInterval
    private let deadline: TimeInterval
    private(set) var decision: ConfirmationAnswer?

    init(request: ConfirmationRequest, commands: any ConfirmationCommands, timeoutMs: Int) {
        category = request.category.title
        reason = request.reason
        let wording = request.cardWording
        question = wording.question
        approve = request.origin.fromScreen ? wording.accept + " anyway" : wording.accept
        decline = request.origin.fromScreen ? wording.decline + ", continue my task" : wording.decline
        id = request.id
        preview = request.preview
        origin = request.origin
        mayMovePointer = request.mayMovePointer
        let seconds = TimeInterval(max(0, timeoutMs)) / 1000
        timeout = seconds
        deadline = request.issuedAt + seconds
        self.commands = commands
    }

    func remaining(at now: TimeInterval = Mono.now()) -> Int {
        guard deadline.isFinite else { return 0 }
        return Int(ceil(min(timeout, max(0, deadline - now))))
    }

    var tickStart: Date {
        let left = deadline.isFinite ? max(0, deadline - Mono.now()) : 0
        return Date.now.addingTimeInterval(left - ceil(left))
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
            do { try await Task.sleep(for: .seconds(delay)) }
            catch { return }
        }
        finish()
    }
}

/// The inline version keeps the decision buttons below the scrolling evidence.
public struct ConfirmationCard: View {
    let request: ConfirmationCardModel

    @State private var enabledID: UUID?
    private let inline: Bool
    private let hearsNo: Bool
    /// `hearsNo`: hands-free listening is on, so a spoken "no" declines. Nothing spoken approves.
    public init(request: ConfirmationCardModel, inline: Bool = false, hearsNo: Bool = false) {
        self.request = request
        self.inline = inline
        self.hearsNo = hearsNo
    }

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

    /// In both layouts: a Yes here also allows the pointer to move.
    @ViewBuilder private var pointerNotice: some View {
        if request.mayMovePointer {
            Label("SpaceWalk may move your mouse pointer for one click, then put it back. Moving the mouse cancels it.", systemImage: "cursorarrow.motionlines")
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var allow: some View {
        Button(request.approve) { request.finish(yes: true) }
            .accessibilityHint("Approve this action once")
            .disabled(!request.origin.matches(request.preview) || (inline && enabledID != request.id))
    }

    @ViewBuilder private var choices: some View {
        Button(request.decline) { request.finish() }.keyboardShortcut(.defaultAction)
        if inline { Spacer(minLength: 4) }
        allow
    }

    private var inlineCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Needs your Yes", systemImage: "hand.raised.fill").font(.headline)
                Spacer()
                Button("Stop all", role: .destructive, action: request.stop)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if request.origin.fromScreen { source }
                    Text(verbatim: request.question).font(.title2.bold())
                    previewText.padding(12).background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
                    Text(verbatim: request.reason)
                    if !request.origin.fromScreen { source }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            pointerNotice   // below the scrolling part, so always in view
            TimelineView(.periodic(from: request.tickStart, by: 1)) { _ in
                Text("Cancels in \(request.remaining()) s" + (hearsNo ? ", or say “no”" : "")).monospacedDigit()
            }
            HStack { choices }.controlSize(.large)
                .task(id: request.id) {
                    // A tap aimed at Stop must not approve a newly arrived question.
                    do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                    enabledID = request.id
                }
        }
        .padding(.horizontal, 24).padding(.bottom, 20)
    }

    public var body: some View {
        Group {
            if inline { inlineCard } else { standalone }
        }
        .task { await request.awaitTimeout() }
        .onDisappear { request.finish() }
        .id(request.id)
    }

    private var standalone: some View {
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
            pointerNotice
            Divider()
            if let decision = request.decision {
                switch decision {
                case .yes: Text("Approved once").bold()
                case .no: Text("Denied").bold()
                case .timedOut: Text("Timed out · Action cancelled").bold()
                }
            } else {
                TimelineView(.periodic(from: request.tickStart, by: 1)) { _ in
                    Label("Denies in \(request.remaining()) s", systemImage: "timer").monospacedDigit()
                }
                ViewThatFits(in: .horizontal) {
                    HStack {
                        Spacer()
                        choices
                    }
                    VStack(alignment: .trailing) { choices }
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }.controlSize(.large)
            }
        }
        .padding(20).frame(width: 470, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(.secondary.opacity(0.4)))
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
