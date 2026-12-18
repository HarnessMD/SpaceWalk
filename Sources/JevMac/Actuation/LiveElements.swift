import ApplicationServices
import Foundation
import JevCore

/// The live sink's element references (wiring card, item 1).
///
/// The runner's perception goes through this wrapper, which remembers the snapshot it last
/// handed out. The sink resolves an element id only in that snapshot, through the perception
/// layer (`ElementResolving`). The runner observes at most twice per step, at its start and again
/// after a Yes, and both happen before any event, so the snapshot is the one the gate judged.
/// An id that the snapshot no longer holds (the screen was read again in between) resolves to
/// nil. The press then fails and the hit test reads `.unknown`, so the step is refused, never
/// guessed. Live input still needs `LiveInput.isAllowed`.
public final class LiveElements: Perceiving, SiteResolving, @unchecked Sendable {
    private let base: any Perceiving & ElementResolving
    private let lock = NSLock()
    private var snapshotId: String?
    private var pid: pid_t?

    public init(_ base: any Perceiving & ElementResolving) { self.base = base }

    public func siteTarget(_ target: SiteTarget, on screen: Observation) async -> String? {
        await (base as? any SiteResolving)?.siteTarget(target, on: screen)
    }

    public func observe() async -> Observation {
        let o = await base.observe()
        lock.withLock { snapshotId = o.snapshotId; pid = o.app.pid > 0 ? o.app.pid : nil }
        return o
    }

    /// The task's app, even behind another (#63). Keys and text then go to its process. An
    /// unreadable app leaves no snapshot, so nothing resolves.
    public func observe(app pinned: AppIdentity?) async -> Observation {
        let o = await base.observe(app: pinned)
        lock.withLock {
            snapshotId = o.unavailable ? nil : o.snapshotId
            pid = !o.unavailable && o.app.pid > 0 ? o.app.pid : nil
        }
        return o
    }

    public func observeApp(_ pinned: AppIdentity?) async -> Observation { await base.observeApp(pinned) }
    public func prepareFirstLook(app: AppIdentity?) async { await base.prepareFirstLook(app: app) }
    public func recentScreen(for words: String) async -> [String] { await base.recentScreen(for: words) }
    public func invalidate() async { await base.invalidate() }

    public func isSame(_ id: String, in snapshotId: String, as other: String, in otherSnapshotId: String) async -> Bool {
        await base.isSame(id, in: snapshotId, as: other, in: otherSnapshotId)
    }

    /// Not a look: keys still go to the app last observed.
    public func frontPid() async -> Int32 { await base.frontPid() }
    public func browser() async -> (app: AppIdentity, running: Bool)? { await base.browser() }
    public func menuPath(titled title: String, in app: AppIdentity) async -> String? { await base.menuPath(titled: title, in: app) }

    /// Hands out no ids, so the last snapshot stays the one that resolves.
    public func fingerprint(app pinned: AppIdentity?) async -> Int? { await base.fingerprint(app: pinned) }

    public func readText(_ on: Bool) async { await base.readText(on) }
    public func screenText() async -> ScreenText { await base.screenText() }
    public func rereadText() async { await base.rereadText() }
    public func under(_ point: ScreenPoint, in app: AppIdentity) async -> UnderPoint { await base.under(point, in: app) }
    public func windowPicture(new: Bool) async -> Int? { await base.windowPicture(new: new) }

    /// The app the runner last observed: keys and text go to its process.
    public var targetPid: pid_t? { lock.withLock { pid } }

    /// The element reference for an id, in the last observed snapshot only.
    public func element(_ id: String) async -> AXUIElement? {
        guard let snapshot = lock.withLock({ snapshotId }) else { return nil }
        return await base.resolve(elementId: id, snapshotId: snapshot)?.ref
    }

    /// The live sink over these references: AXPress, the hit test and keys to the task's app.
    /// Refuses everything unless `LiveInput.isAllowed`.
    public func sink() -> CGEventSink {
        .live(targetPid: { [self] in targetPid }, resolve: { [self] id in await element(id) })
    }
}
