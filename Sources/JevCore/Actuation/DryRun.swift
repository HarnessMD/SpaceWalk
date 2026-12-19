import Foundation
import Synchronization

/// A dry run: the whole loop on the real screen with nothing sent. These two take the place of the
/// live sink and the live executor, and neither can reach the system. Which pair a request gets is decided
/// once, when it starts (`RequestMode`): a request that began as a dry run never acts.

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
        case .press, .gesture, .clickInApp, .clickWithPointer, .mouseDown, .keyDown, .scroll: await sleep(showMs)
        case .text, .mouseMove, .mouseUp, .keyUp: break
        }
    }
    public var acts: Bool { false }
}

/// Says each step was accepted and runs none.
public struct DryRunExecutor: Executing {
    public init() {}
    public func execute(_ candidate: Candidate, observation: Observation) async -> ExecutionOutcome {
        ExecutionOutcome(result: ActionResult(dispatchId: "", status: .acknowledged, detail: "Dry run: shown, not done.", tookMs: 0),
                         verification: Verification(dispatchId: "", expected: candidate.expectedPostcondition, observed: "", outcome: .unknown, evidence: .none, nextStep: "dry run"))
    }
}

/// Whether the request that is running is a dry run. `TypedSession` sets it when a request starts, after the
/// one before has ended.
public final class RequestMode: Sendable {
    /// The first input of a step: when it was sent, and whether the person was asked first. A step that asked
    /// waited for them, so its time says nothing about ours.
    struct FirstInput: Sendable { var at: Double, asked: Bool }
    private struct Step { var asked = false; var onFirst: (@Sendable (FirstInput) -> Void)? }
    private let dry = Mutex(true)
    private let step = Mutex(Step())
    public init() {}
    public var isDryRun: Bool { dry.withLock { $0 } }
    func set(dryRun: Bool) { dry.withLock { $0 = dryRun } }

    /// A step starts: `onFirst` is called once, at its first input, and never for a step that sends none.
    func stepBegins(_ onFirst: @escaping @Sendable (FirstInput) -> Void) { step.withLock { $0 = Step(onFirst: onFirst) } }
    func stepEnds() { step.withLock { $0 = Step() } }
    /// The confirmation card opened for this step.
    public func noteAsked() { step.withLock { $0.asked = true } }
    /// `at` is from just before the input went out.
    fileprivate func noteInput(at: Double) {
        let was = step.withLock { s in defer { s.onFirst = nil }; return s }
        was.onFirst?(FirstInput(at: at, asked: was.asked))
    }
}

/// The dry-run sink or the live one, as the running request started.
public struct RequestSink: EventSink {
    private let mode: RequestMode, dry: any EventSink, live: any EventSink
    public init(mode: RequestMode, dry: any EventSink = DryRunSink(), live: any EventSink) { self.mode = mode; self.dry = dry; self.live = live }
    private var sink: any EventSink { mode.isDryRun ? dry : live }
    public func post(_ event: InputEvent) async throws {
        let at = Mono.now()
        try await sink.post(event)
        mode.noteInput(at: at)   // one that throws was not sent
    }
    public var acts: Bool { sink.acts }
    public func check(_ point: ScreenPoint, isOn elementId: String) async throws { try await sink.check(point, isOn: elementId) }
}

/// The dry-run executor or the live one, as the running request started.
public struct RequestExecutor: Executing {
    private let mode: RequestMode, live: (any Executing)?
    public init(mode: RequestMode, live: (any Executing)?) { self.mode = mode; self.live = live }
    public func execute(_ candidate: Candidate, observation: Observation) async -> ExecutionOutcome {
        mode.noteInput(at: Mono.now())
        if mode.isDryRun { return await DryRunExecutor().execute(candidate, observation: observation) }
        if let live { return await live.execute(candidate, observation: observation) }
        return ExecutionOutcome(result: ActionResult(dispatchId: "", status: .failed, detail: "I can't do that step here.", tookMs: 0),
                                verification: Verification(dispatchId: "", expected: candidate.expectedPostcondition, observed: "", outcome: .failed, evidence: .none, nextStep: ""))
    }
}

extension Candidate {
    /// The step in a person's words: "Click New Note", "Type “buy milk” in Title". The typed words are the
    /// user's own; the names come from the control, never from a model.
    public var plainWords: String {
        if case .shortcut(let combo) = brainInput { return "Press " + combo.label }
        if case .gesture(let gesture) = brainInput {
            switch gesture {
            case .point: return "Click in the front window"
            case .drag: return "Drag " + (label ?? "item")
            case .doubleClick: return "Double-click " + (label ?? "item")
            case .rightClick: return "Right-click " + (label ?? "item")
            }
        }
        let name = label.flatMap { $0.isEmpty ? nil : $0.count > AgentCursorState.labelLimit ? String($0.prefix(AgentCursorState.labelLimit - 1)) + "…" : $0 }
        switch action {
        case .workflow(let flow): return flow.label
        case .pim(let flow): return flow.label
        case .systemWorkflow(let flow): return flow.label
        case .appleMusicSearch(let name): return "Search Music for \(name)"
        case .spotifySearch(let name):
            switch spotifyControl {
            case .nowPlayingPlay: return "Play"
            case .nowPlayingPause: return "Pause"
            case .some(let control): return "Spotify: " + control.rawValue
            case nil: return "Search Spotify for \(name)"
            }
        case .openFolder(let name): return "Open \(name) in Finder"
        case .openFile(let name, _): return "Find file \(name)"
        case .openApp(_, let app): return "Open \(app)"
        case .closeApp(_, let name): return "Quit \(name)"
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
        case .workflow, .pim, .systemWorkflow, .openFolder, .openFile, .appleMusicSearch, .spotifySearch, .openApp, .openSite, .webSearch, .newNote, .goBack, .menuItem, .takePhoto: true
        case .typeText, .clickElement, .pressEnter, .pressEscape, .scroll: false
        case .closeApp: true
        }
    }
}
