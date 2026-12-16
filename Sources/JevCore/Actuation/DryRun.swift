import Foundation

/// A dry run: the whole loop on the real screen with nothing sent. These two take the place of the
/// live sink and the live executor, and neither can reach the system, so there is no switch to get wrong.

/// Accepts every event and posts none. It waits a moment at each visible one, so a person can follow
/// the agent cursor.
public struct DryRunSink: EventSink {
    private let showMs: Int
    private let sleep: @Sendable (Int) async -> Void
    public init(showMs: Int = 900, sleep: @escaping @Sendable (Int) async -> Void = { ms in try? await Task.sleep(for: .milliseconds(ms)) }) {
        self.showMs = showMs; self.sleep = sleep
    }
    public func post(_ event: InputEvent) async throws {
        switch event {
        case .press, .mouseDown, .keyDown, .scroll: await sleep(showMs)
        case .text, .mouseMove, .mouseUp, .keyUp: break
        }
    }
}

/// Says each step was accepted and runs none.
public struct DryRunExecutor: Executing {
    public init() {}
    public func execute(_ candidate: Candidate, observation: Observation) async -> ExecutionOutcome {
        ExecutionOutcome(result: ActionResult(dispatchId: "", status: .acknowledged, detail: "Dry run: shown, not done.", tookMs: 0),
                         verification: Verification(dispatchId: "", expected: candidate.expectedPostcondition, observed: "", outcome: .unknown, evidence: .none, nextStep: "dry run"))
    }
}

extension Candidate {
    /// The step in a person's words: "Click New Note", "Type “buy milk” in Title". The typed words are the
    /// user's own; the names come from the control, never from a model.
    public var plainWords: String {
        let name = label.flatMap { $0.isEmpty ? nil : $0.count > AgentCursorState.labelLimit ? String($0.prefix(AgentCursorState.labelLimit - 1)) + "…" : $0 }
        switch action {
        case .openApp(_, let app): return "Open \(app)"
        case .newNote: return "Make a new note"
        case .typeText(let text, _): return "Type “\(text)”" + (name.map { " in \($0)" } ?? "")
        case .webSearch(_, let query, let site): return "Search \(site) for “\(query)”"
        case .openSite(_, let site): return "Open \(site)"
        case .takePhoto: return "Take a photo"
        case .clickElement: return "Click \(name ?? "the control")"
        case .pressEnter: return "Press Return"
        case .pressEscape: return "Press Escape"
        case .scroll(let direction, _): return direction == .up ? "Scroll up" : "Scroll down"
        case .goBack: return "Go back"
        case .menuItem(_, let path): return "Choose " + path
        }
    }
}

extension Action {
    /// After one of these the next step belongs to another screen, which a dry run never gets to.
    var leavesTheScreen: Bool {
        switch self {
        case .openApp, .openSite, .webSearch, .newNote, .goBack, .menuItem, .takePhoto: true
        case .typeText, .clickElement, .pressEnter, .pressEscape, .scroll: false
        }
    }
}
