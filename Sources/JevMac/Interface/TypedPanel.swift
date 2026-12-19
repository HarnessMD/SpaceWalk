import Foundation
import Synchronization
import JevCore

/// The typed path, assembled (wiring card, item 2; the join agreed with Jim). It builds one
/// perception for the loop and the runner, the live sink over that perception's element
/// references, the runner, and the panel's host on top.
///
/// The loop's own events (`.executed` for each step, `.notice` when a request ends without being
/// done) go to the host and to `onEvent` (RunUI). The runner's events reach the host by
/// themselves, and `onEvent` too. Give the perception no ScreenReader until the frames gate (#54)
/// is in: no screen frame reaches a model before private windows are caught.
@MainActor
public struct TypedPanel {
    public let host: PanelHost
    public let session: TypedSession
    public let history: WayBack
    /// The perception the loop and the runner share; the live sink resolves ids through it.
    public let perception: LiveElements

    /// - Parameters:
    ///   - inner: runs the steps the runner delegates once they pass the gate: opening an app,
    ///     menu commands, searches, scrolling.
    ///   - lock: shared with the voice session when both run (#69): one acts at a time.
    ///   - sink: the event sink. Leave it nil in the app for the live sink, which refuses
    ///     everything without `LiveInput.isAllowed`. Tests pass a recording sink.
    ///   - apps: the apps installed on this Mac, so any of them can be opened by name.
    ///   - log: gets each request, each decision and how the request ended, without the user's words.
    ///   - dryRun: show every step and send nothing. `sink` and `inner` are not used at all then. Asked once for
    ///     each request, when it starts.
    public init(perception base: any Perceiving & ElementResolving, decider: any Decider, inner: (any Executing)?,
                confirmer: any Confirmer = DenyingConfirmer(), allowPointer: Bool = false, lock: ActingLock? = nil,
                sink: (any EventSink)? = nil, apps: [Config.AppEntry] = [], dryRun: @autoclosure @escaping @Sendable () -> Bool = false, log: RunLog? = nil,
                hardPlanner: HardPlanner? = nil, models: (picker: (any CommandPicker)?, planner: (any Planner)?) = (nil, nil), onEvent: @escaping @Sendable (SessionEvent) -> Void = { _ in }) {
        let live = LiveElements(base)
        // The session is made before the host, and calls in off the main actor.
        let link = HostLink()
        let history = WayBack()
        self.history = history
        let session = TypedSession(perception: live, decider: decider, apps: apps, dryRun: dryRun(), log: log,
                                   picker: models.picker, localPlanner: models.planner, hardPlanner: hardPlanner, history: sink == nil ? history : nil) { event in
            onEvent(event)
            Task { @MainActor in link.host?.handle(event) }
        }
        let prepare: ActionRunner.PrepareFocus? = sink == nil ? live.prepareFocus : nil
        let sink = RequestSink(mode: session.mode, live: sink ?? live.sink())
        let inner = RequestExecutor(mode: session.mode, live: inner), allowPointer = allowPointer && !dryRun()
        host = PanelHost(replanner: session, lock: lock) { events in
            let runner = ActionRunner(sink: sink, perception: live, confirmer: confirmer, inner: inner, allowPointer: allowPointer,
                                      ownPid: ProcessInfo.processInfo.processIdentifier, prepareFocus: prepare,
                                      onEvent: { [mode = session.mode] in
                                          if case .pendingConfirmation(.some) = $0 { mode.noteAsked() }
                                          events($0); onEvent($0)
                                      })
            session.attach(runner)
            return runner
        }
        link.host = host
        self.session = session
        perception = live
    }
}

/// A weak way back to the host: the host holds the session, so the session must not hold it.
private final class HostLink: Sendable {
    private struct Weak { weak var host: PanelHost? }
    private let ref = Mutex(Weak())
    var host: PanelHost? {
        get { ref.withLock { $0.host } }
        set { ref.withLock { $0.host = newValue } }
    }
}
