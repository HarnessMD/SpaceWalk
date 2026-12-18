import AppKit
import ApplicationServices
import Foundation
import JevCore

/// Live mode's perception: from the moment the talk key goes down (and all the time in Always on) it writes the app in
/// front, its window title and the focused control's role into the `ContextStore` on every change, walks the window's
/// accessibility tree on change, and lets the background reader fill the tree's gaps from pixels. All of it happens while
/// the user is still speaking, so a request that starts on release finds a fresh look waiting.
///
/// Privacy is the store's, applied as each source writes; this class also never reads the title of a private window
/// or anything of a blocked app. It reads; it never acts.
@MainActor
public final class LiveFeed {
    public let store: ContextStore
    private let perception: MacPerception
    private let log: RunLog?
    private var holding = false, continuous = false, lingering = false, active = false
    private var token: NSObjectProtocol?
    private var walking = false, walkAgain = false
    private var freshness: Task<Void, Never>?
    private var ending: Task<Void, Never>?
    private lazy var observer = AppObserver([kAXFocusedWindowChangedNotification, kAXFocusedUIElementChangedNotification,
                                             kAXWindowCreatedNotification, kAXMainWindowChangedNotification]) { [weak self] _ in
        self?.changed()
    }

    /// While the key is held the tree is kept younger than this, so the request's first look is a cache hit.
    static let holdRefreshMs = 900.0
    /// How long the feed keeps going after the key comes up, for the request that starts then.
    static let lingerS = 5.0

    public init(store: ContextStore, perception: MacPerception, log: RunLog? = nil) {
        self.store = store; self.perception = perception; self.log = log
    }

    /// The talk key went down.
    public func holdBegan() {
        holding = true
        ending?.cancel(); ending = nil; lingering = false
        update()
    }

    /// The talk key came up: keep reading a little longer for the request, then stop unless Always on.
    public func holdEnded() {
        holding = false
        lingering = true
        ending?.cancel()
        ending = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.lingerS))
            guard !Task.isCancelled, let self else { return }
            self.lingering = false; self.ending = nil
            self.update()
        }
    }

    /// Always on: the feed runs continuously, on changes only.
    public func setContinuous(_ on: Bool) {
        guard on != continuous else { return }
        continuous = on
        update()
    }

    private func update() {
        let want = holding || continuous || lingering
        if want, !active { activate() }
        else if !want, active { deactivate() }
        else if want { changed() }
    }

    private func activate() {
        active = true
        let started = Mono.now()
        token = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            let pid = (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier ?? 0
            MainActor.assumeIsolated {
                self?.observer.attach(pid: pid)
                self?.changed()
            }
        }
        observer.attach(pid: NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0)
        let store = store
        Task { [perception] in
            await perception.setOnText { lines in store.write(ocrLines: lines) ; Task { @MainActor [weak self] in self?.walk() } }
            await perception.live(true)
        }
        changed()
        freshness = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self else { return }
                if self.holding, (self.store.snapshot().ageMs(.tree) ?? .infinity) >= Self.holdRefreshMs { self.walk(maxAgeMs: Self.holdRefreshMs) }
            }
        }
        log?.log("live_feed", ["on": .bool(true), "front_ms": .number(((Mono.now() - started) * 10000).rounded() / 10)])
    }

    private func deactivate() {
        active = false
        if let token { NSWorkspace.shared.notificationCenter.removeObserver(token) }
        token = nil
        observer.detach()
        freshness?.cancel(); freshness = nil
        Task { [perception] in
            await perception.live(false)
            await perception.setOnText(nil)
        }
        store.dropScreen()
        log?.log("live_feed", ["on": .bool(false)])
    }

    /// Something in front changed: the front app now (about 1 ms), the tree after it.
    private func changed() {
        guard active else { return }
        writeFront()
        walk()
    }

    private func writeFront() {
        guard let running = NSWorkspace.shared.frontmostApplication else { return }
        let app = AppIdentity(name: running.localizedName ?? "", bundleId: running.bundleIdentifier ?? "", pid: running.processIdentifier)
        // A blocked app: only which app it is.
        guard !ContextStore.blocked(app.bundleId), app.pid > 0, AXIsProcessTrusted() else {
            store.write(front: LiveFront(app: app))
            return
        }
        let window = AX.focusedWindow(AX.app(app.pid))
        let title = window.flatMap { AX.string($0, kAXTitleAttribute) }
        let hidden = perception.isPrivate(app, window: window, title: title)
        let field = hidden ? nil : AX.focusedField(pid: app.pid)
        store.write(front: LiveFront(app: app, windowTitle: hidden ? nil : title, focusedRole: field?.role,
                                     secureFocus: field?.secure ?? false, privateWindow: hidden))
    }

    /// One walk at a time through the shared perception; changes during it ask for one more.
    private func walk(maxAgeMs: Double = Double(Config.snapshotTtlMs)) {
        guard active else { return }
        if walking { walkAgain = true; return }
        walking = true
        Task { [weak self, perception, store] in
            let seen = await perception.peek(maxAgeMs: maxAgeMs)
            store.write(tree: seen)
            guard let self else { return }
            self.walking = false
            if self.walkAgain { self.walkAgain = false; self.walk() }
        }
    }
}
