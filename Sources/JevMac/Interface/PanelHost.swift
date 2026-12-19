import Foundation
import Observation
import Synchronization
import class JevCore.SpeechTiming
import class JevCore.ActionRunner
import class JevCore.ActingLock
import struct JevCore.AgentCursorState
import struct JevCore.PlanChecklist
import protocol JevCore.Replanning
import enum JevCore.BrainDisplay
import enum JevCore.SessionEvent
import enum JevCore.Mono
import enum JevCore.RequestTiming
import enum JevCore.WindowVisibility

/// The host behind the panel: `PanelCommands` over a real `ActionRunner` (god, phase 2).
/// Resume, Stop and the kill switch go to the runner; a fresh instruction resumes the runner,
/// starts a new task and goes to the `Replanning` hook. Darrell's views read `activity`,
/// `runState` and `takenOver`. It reads no screen and posts no input itself.
@Observable @MainActor
public final class PanelHost: PanelCommands {
    /// What the panel shows: ready, acting, paused (with the reason) or stopped.
    public private(set) var activity: PanelActivity = .ready
    struct CompletedStep: Equatable {
        let label: String
        let verified: Bool
    }
    private(set) var completedSteps: [CompletedStep] = []
    public private(set) var hasUnverifiedStep = false
    public private(set) var request: String?
    /// What the request is starting now, while no step is on ("Looking…", "Deciding…", the next step's words). Nil between requests.
    public private(set) var stage: String?
    /// The request's plan as it ticks, for the notch. Nil between requests and for a request without a plan.
    public private(set) var plan: PlanChecklist?
    /// The runner's own state, as of the last sync.
    public private(set) var runState: ActionRunner.State = .ready
    /// The takeover notice while the user has taken over ("You took over.", or the app-switch
    /// notice). Nil otherwise.
    public private(set) var takenOver: String?
    /// The last refusal or failure sentence ("I can't click Export while Notes is behind another
    /// window. …"), shown on Ready until the next command. Nil otherwise.
    public private(set) var notice: String?
    /// The task's app and whether it is in front (`SessionEvent.taskScope`), for the scope
    /// outline. Nil app before a task has started.
    public private(set) var taskApp: String?
    public private(set) var visibility: WindowVisibility = .unknown
    /// What the panel's "Seeing" row and outline get. Only a task app known to be in front draws
    /// the outline; covered or unread hides it and names the app. No task yet: nothing to hide.
    public var windowVisibility: PanelWindowVisibility {
        guard let taskApp else { return .frontmost }
        return visibility == .front ? .frontmost : .covered(app: taskApp)
    }
    /// The agent cursor's last state, so the views map it themselves (acting, showing): the
    /// host never parses its label.
    public private(set) var cursor: AgentCursorState?
    public private(set) var dock: PanelDock = .center
    public private(set) var dragOffset: CGFloat = 0
    public private(set) var scope: ViewingScope = .window

    public let runner: ActionRunner
    /// The work the last command started. Tests await it.
    @ObservationIgnored public private(set) var pending: Task<Void, Never>?

    private let replanner: any Replanning
    /// Shared with the voice session (#69): a request runs only while the voice side isn't acting.
    private let lock: ActingLock?
    private let revoke: @MainActor () -> Void
    private let inbox: EventInbox
    @ObservationIgnored private var step: String?
    @ObservationIgnored private var reason: String?
    @ObservationIgnored private var done = 0
    /// Requests taken and not yet ended. Between steps the panel says Thinking, not Ready.
    @ObservationIgnored private var open = 0
    /// A takeover or a stop was heard and nothing has started since: the Paused reason or the
    /// Stopped line already says what happened, so the cut-off step's outcome is no notice (Pam).
    @ObservationIgnored private var interrupted = false

    /// `makeRunner` builds the runner with the event sink it is given, so every runner event
    /// reaches the host in order. Other session events go to `handle(_:)`.
    public init(replanner: any Replanning, lock: ActingLock? = nil, revokeHostedVision: @escaping @MainActor () -> Void = {},
                makeRunner: (@escaping @Sendable (SessionEvent) -> Void) -> ActionRunner) {
        let inbox = EventInbox()
        let ref = HostRef()
        self.inbox = inbox
        self.replanner = replanner
        self.lock = lock
        self.revoke = revokeHostedVision
        self.runner = makeRunner { event in
            inbox.put(event)
            Task { @MainActor in ref.host?.drain() }
        }
        ref.host = self
        // The voice side's pause pauses this task; its kill phrase and mouse corner stop it.
        let runner = self.runner
        lock?.register(.panel) { why in
            if why == .paused { await runner.takeOver(reason: why.sentence) } else { await runner.stop() }
        }
    }

    // MARK: PanelCommands

    /// The Stop button: cancel everything and stop the task.
    public func stopAll() { pending = Task { await runner.stop(); await sync() } }

    /// The kill switch, from a hotkey handled outside the runner. The same as Stop.
    public func kill() { stopAll() }

    /// A nil text starts a new request. With no notch, keep normal answer notices.
    @ObservationIgnored public var onDisplay: ((String?, [String], Int) -> Void)?
    private var displayID = UUID()

    private func display(_ id: UUID, _ work: @MainActor () async -> Void) async {
        guard id == displayID else { return }
        guard let onDisplay else { return await work() }
        // Snapshots are cumulative. Bound the queue and drain the last one before .ready.
        let (updates, sink) = AsyncStream<(String, [String], Int)>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let reader = Task { @MainActor in
            for await (text, labels, count) in updates {
                guard id == self.displayID else { break }
                if self.activity != .ready && self.runState != .stopped {
                    onDisplay(text, labels, count)
                }
            }
        }
        await BrainDisplay.$update.withValue({ text, labels, count in
            sink.yield((text, labels, count))
        }) { await work() }
        sink.finish()
        await reader.value
    }

    /// The Resume button: the only way back after a takeover. Cancelled steps stay cancelled;
    /// the loop plans the task again from a fresh observation.
    public func resume() {
        let input = Mono.now()
        pending = Task {
            guard take() else { return }
            defer { lock?.release(.panel) }
            begin(); defer { end() }
            let id = displayID
            await runner.resume()
            reason = nil; notice = nil; interrupted = false
            await sync()
            await runner.taskStarted()
            await RequestTiming.$submitted.withValue(input) { await display(id) { await replanner.continueTask() } }
            await runner.taskEnded()
        }
    }

    /// A fresh instruction: resume (after a takeover or a stop), start a new task, then replan.
    public func submit(_ draft: String) {
        let input = Mono.now()
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        pending = Task {
            // A refusal or a no-op leaves no first dispatch to retire the prefix.
            defer { SpeechTiming.current?.continued() }
            guard SpeechTiming.current?.cancelled != true, take() else { return }
            defer { lock?.release(.panel) }
            request = text; notice = nil; completedSteps = []; hasUnverifiedStep = false
            begin(); defer { end() }
            let id = displayID
            await runner.resume()
            await runner.beginTask()
            reason = nil; step = nil; done = 0; notice = nil; interrupted = false
            await sync()
            await runner.taskStarted()
            await RequestTiming.$submitted.withValue(input) { await display(id) { await replanner.replan(text) } }
            await runner.taskEnded()
        }
    }

    /// Said at once, before anything that can wait: the user sees that the request was taken.
    private func begin() {
        displayID = UUID()
        onDisplay?(nil, [], 0)
        open += 1; stage = nil; plan = nil; activity = .thinking
    }
    private func end() {
        open -= 1
        if open == 0 { stage = nil; plan = nil }
        if open == 0, activity == .thinking { activity = .ready }
    }

    /// The mouse corner while voice is paused (#69): stop the task if a request is open or the
    /// runner has anything queued or running.
    public func stopIfActing() async {
        await runner.stopIfActing(requestOpen: lock?.holder == .panel)
    }

    /// Takes the shared lock for one request. Refused while the voice side is acting: nothing is
    /// resumed or planned, and the panel says why.
    private func take() -> Bool {
        guard let lock, !lock.acquire(.panel) else { return true }
        notice = ActingLock.refusal(.panel)
        return false
    }

    public func dock(_ position: PanelDock) { dock = position }
    public func drag(horizontalOffset: CGFloat) { dragOffset = horizontalOffset }
    public func setScope(_ scope: ViewingScope) { self.scope = scope }
    public func revokeHostedVision() { revoke() }

    // MARK: state

    /// A session event for the panel (the runner's arrive by themselves).
    public func handle(_ event: SessionEvent) {
        inbox.put(event)
        drain()
    }

    /// Reads the runner's state and sets what the panel shows.
    public func sync() async {
        let state = await runner.state
        apply(inbox.take())
        runState = state
        switch state {
        case .paused:
            let why = reason ?? ActionRunner.pausedByYou
            takenOver = why
            activity = .paused(step: step ?? "", reason: why)
        case .stopped:
            takenOver = nil
            activity = .stopped(count: done)
        case .ready, .running:
            takenOver = nil
            switch activity {
            case .paused, .stopped: activity = open > 0 ? .thinking : .ready
            default: break
            }
        }
    }

    /// A takeover or a stop from the runner itself (input, the kill switch): read its state.
    /// Not stored in `pending`, which belongs to the last command.
    func drain() {
        if apply(inbox.take()) { Task { await sync() } }
    }

    /// Returns true when the runner's state may have changed (a takeover, a stop).
    @discardableResult
    private func apply(_ events: [SessionEvent]) -> Bool {
        var changed = false
        for event in events {
            switch event {
            case .agentCursor(let s):
                cursor = s
                switch s.phase {
                case .acting, .typing:
                    notice = nil; interrupted = false
                    step = s.label
                    if runState == .ready || runState == .running { activity = .acting(step: step ?? "") }
                case .showing:
                    guard !interrupted else { continue }
                    // Drive off, "Look here": the cursor marks the target and nothing is clicked.
                    step = s.label
                    if runState == .ready || runState == .running { activity = .showing(target: step ?? "") }
                case .idle, .hidden:
                    switch activity {
                    case .acting, .showing: activity = open > 0 ? .thinking : .ready
                    default: break
                    }
                default: break
                }
            case .executed(_, let outcome):
                if outcome.result.status != .failed {
                    done += 1
                    let verified = outcome.verification.outcome == .verified
                    if !verified { hasUnverifiedStep = true }
                    completedSteps.append(CompletedStep(label: step ?? "Step completed", verified: verified))
                    if completedSteps.count > 20 { completedSteps.removeFirst() }
                    step = nil
                } else if !interrupted {
                    notice = "Failed: " + outcome.result.detail.split(whereSeparator: { $0.isNewline }).joined(separator: " ")
                } else if outcome.result.detail == ActionRunner.tookOverDuring {
                    // Cut off partway by the user: keep the half-done warning as the Paused reason.
                    reason = outcome.result.detail
                    changed = true
                }
            case .stage(let name):
                if open > 0 { stage = name }
            case .plan(let list):
                if open > 0 { plan = list }
            case .notice(let sentence):
                // The loop's sentence when a request ends without being done (TypedSession).
                // Shown like the last failure; a takeover or stop has already said why.
                if !interrupted { notice = sentence }
            case .taskScope(let app, let v):
                taskApp = app; visibility = v
            case .cancelled(let why):
                reason = why
                if why == "Stopped" { notice = why; activity = .ready; step = nil }
                interrupted = true
                changed = true
            default: break
            }
        }
        return changed
    }
}

/// The runner's events, in the order it sent them. The runner calls in synchronously.
private final class EventInbox: Sendable {
    private let items = Mutex<[SessionEvent]>([])
    func put(_ e: SessionEvent) { items.withLock { $0.append(e) } }
    func take() -> [SessionEvent] { items.withLock { let all = $0; $0 = []; return all } }
}

/// Lets the runner's event sink reach the host built after it.
private final class HostRef: @unchecked Sendable {
    @MainActor weak var host: PanelHost?
}
