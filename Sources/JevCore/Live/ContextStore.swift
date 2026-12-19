import Foundation
import Synchronization

/// Where a piece of live context came from.
public enum LiveSource: String, Sendable, CaseIterable {
    /// The user's spoken words, partial or final.
    case words
    /// The app in front, its window title and the focused control's role: on every change, about 1 ms.
    case front
    /// The accessibility walk of the front window: on change, up to about 150 ms.
    case tree
    /// Text read from pixels where the tree has gaps: in the background, 100 to 400 ms.
    case ocr
    /// The plan's checklist: a step started, was verified or failed.
    case step
}

/// The app in front as the live feed saw it. Never what its window shows.
public struct LiveFront: Sendable, Equatable {
    public var app: AppIdentity
    /// Nil for a private window or a blocked app (the store drops it).
    public var windowTitle: String?
    /// Local only. A browser title may change while the same window loads.
    public var browserWindow: UUID?
    public var openApps: [String] = []
    public var tabs: [String] = []
    public var selection: String?

    public func sameWindow(as other: LiveFront) -> Bool {
        guard app.isSame(as: other.app), ContextStore.withheld(self) == nil,
              ContextStore.withheld(other) == nil else { return false }
        if let browserWindow, let current = other.browserWindow { return browserWindow == current }
        return windowTitle == other.windowTitle
    }
    /// The focused control's accessibility role (`AXTextField`), never its value.
    public var focusedRole: String?
    public var secureFocus: Bool
    /// A browser's private window, or another window nothing may be read from.
    public var privateWindow: Bool

    public init(app: AppIdentity, windowTitle: String? = nil, focusedRole: String? = nil, secureFocus: Bool = false, privateWindow: Bool = false) {
        self.app = app; self.windowTitle = windowTitle; self.focusedRole = focusedRole; self.secureFocus = secureFocus; self.privateWindow = privateWindow
    }

    static let editableRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "textbox"]
    /// A text field that is not a password field has the focus.
    public var editableFocus: Bool { !secureFocus && focusedRole.map(Self.editableRoles.contains) == true }
}

/// The words heard so far in the utterance that is open.
public struct LiveWords: Sendable, Equatable {
    public var text: String
    public var isFinal: Bool
    public init(text: String, isFinal: Bool) { self.text = text; self.isFinal = isFinal }
}

/// What woke the decision loop.
public enum LiveEvent: Sendable, Equatable {
    case words(final: Bool)
    /// The front app, the tree or the recognised text changed.
    case screen(LiveSource)
    /// A plan's step started, was verified or failed.
    case step
}

/// One copy of everything the store holds, as it was at `version`. Taking one never waits for a source.
public struct LiveSnapshot: Sendable {
    public var version = 0
    public var words: LiveWords?
    public var front: LiveFront?
    /// The newest walk, privacy-filtered. It can be of an app that is no longer in front: compare `front`.
    public var tree: Observation?
    /// How many lines the last reading of pixels brought.
    public var ocrLines = 0
    public var plan: PlanChecklist?
    /// When each source last wrote, on the `Mono` clock.
    public var at: [LiveSource: Double] = [:]
    /// Why the screen is held back, as a token of ours: `private_window`, `blocked_app`, `secure_field`. Nil when it is not.
    public var withheld: String?

    public init() {}

    /// How old a source is, in ms; nil when it never wrote.
    public func ageMs(_ source: LiveSource, now: Double = Mono.now()) -> Double? { at[source].map { max(0, (now - $0) * 1000) } }

    /// What the router and the planner may know of the screen, when the front app is fresher than `maxAgeS` and nothing is
    /// held back. The page's host comes from a walk of the same app, never from its text.
    public func screenContext(maxAgeS: Double = 1.5, now: Double = Mono.now()) -> ScreenContext? {
        guard withheld == nil, let front, let seen = at[.front], now - seen <= maxAgeS else { return nil }
        let host = tree.flatMap { $0.app.isSame(as: front.app) ? $0.pageHost : nil }
        return ScreenContext(bundleId: front.app.bundleId, appName: front.app.name, host: host, editableFocus: front.editableFocus)
    }
}

/// The one live context every source writes into, each write stamped with its time. The freshest copy wins.
///
/// Readers take a snapshot and never wait: every call is nonisolated over one lock held only to copy or replace a value,
/// so a reader never queues behind a slow source. It is an actor by type so the app has one identity to hand around.
///
/// Privacy is applied when a source writes, so nothing downstream can see what it must not: a private window or a
/// blocked app leaves only which app is in front, and a password field's elements never enter it. The user's words are
/// kept as heard; the screen's text never becomes words (the decision loop acts on `words` only).
public actor ContextStore {
    private nonisolated let state = Mutex(LiveSnapshot())
    private nonisolated let listeners = Mutex<[UUID: AsyncStream<LiveEvent>.Continuation]>([:])

    public init() {}

    /// The newest copy of everything. Never waits for a source.
    public nonisolated func snapshot() -> LiveSnapshot { state.withLock { $0 } }

    /// Every write that changed something, from now on. Ends when the store is gone.
    public nonisolated func events() -> AsyncStream<LiveEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: LiveEvent.self, bufferingPolicy: .bufferingNewest(64))
        let id = UUID()
        listeners.withLock { $0[id] = continuation }
        continuation.onTermination = { [weak self] _ in self?.listeners.withLock { _ = $0.removeValue(forKey: id) } }
        return stream
    }

    private nonisolated func emit(_ event: LiveEvent) {
        for c in listeners.withLock({ Array($0.values) }) { c.yield(event) }
    }

    /// The words of the open utterance. An empty text clears them.
    public nonisolated func write(words text: String, isFinal: Bool, at time: Double = Mono.now()) {
        let changed = state.withLock { s -> Bool in
            let new: LiveWords? = text.isEmpty ? nil : LiveWords(text: text, isFinal: isFinal)
            guard s.words != new else { return false }
            s.words = new; s.at[.words] = time; s.version += 1
            return true
        }
        if changed { emit(.words(final: isFinal)) }
    }

    public nonisolated func write(front raw: LiveFront, at time: Double = Mono.now()) {
        let front = Self.filtered(raw)
        let changed = state.withLock { s -> Bool in
            s.at[.front] = time
            guard s.front != front else { return false }
            s.front = front; s.version += 1
            s.withheld = Self.withheld(front)
            // A walk of another app, or of a window that may not be read, is out of date or must go.
            if let tree = s.tree, s.withheld != nil, tree.app.isSame(as: front.app) { s.tree = Self.filtered(tree, front: front) }
            return true
        }
        if changed { emit(.screen(.front)) }
    }

    public nonisolated func write(tree raw: Observation, at time: Double? = nil) {
        let changed = state.withLock { s -> Bool in
            let tree = Self.filtered(raw, front: s.front)
            s.at[.tree] = time ?? raw.takenAt
            let same = s.tree.map { $0.app.isSame(as: tree.app) && $0.elements == tree.elements && $0.pageHost == tree.pageHost } ?? false
            s.tree = tree
            if s.front.map({ $0.app.isSame(as: tree.app) }) != false { s.withheld = s.front.flatMap(Self.withheld) ?? Self.withheld(tree) }
            guard !same else { return false }
            s.version += 1
            return true
        }
        if changed { emit(.screen(.tree)) }
    }

    /// Text was read from pixels. The lines themselves arrive merged into the next `tree`.
    public nonisolated func write(ocrLines count: Int, at time: Double = Mono.now()) {
        state.withLock { s in s.ocrLines = count; s.at[.ocr] = time; s.version += 1 }
        emit(.screen(.ocr))
    }

    public nonisolated func write(plan: PlanChecklist, at time: Double = Mono.now()) {
        let changed = state.withLock { s -> Bool in
            s.at[.step] = time
            guard s.plan != plan else { return false }
            s.plan = plan; s.version += 1
            return true
        }
        if changed { emit(.step) }
    }

    /// Live mode ended: the screen goes, the words and the plan stay until the next utterance.
    public nonisolated func dropScreen() {
        state.withLock { s in
            s.front = nil; s.tree = nil; s.ocrLines = 0; s.withheld = nil
            for source in [LiveSource.front, .tree, .ocr] { s.at[source] = nil }
            s.version += 1
        }
    }

    // MARK: privacy, on write

    /// A blocked app or one nothing is ever read from (passwords, the lock screen).
    public nonisolated static func blocked(_ bundleId: String) -> Bool {
        let id = bundleId.lowercased()
        return Config.denyApps.contains { $0.lowercased() == id } || Blackout.defaultApps.contains { $0.lowercased() == id }
    }

    nonisolated static func withheld(_ front: LiveFront) -> String? {
        if blocked(front.app.bundleId) { return "blocked_app" }
        if front.privateWindow { return "private_window" }
        if front.secureFocus { return "secure_field" }
        return nil
    }

    nonisolated static func withheld(_ tree: Observation) -> String? {
        if blocked(tree.app.bundleId) { return "blocked_app" }
        if tree.blackedOut { return "private_window" }
        if tree.focusedField?.secure == true { return "secure_field" }
        return nil
    }

    /// A private window or a blocked app keeps only which app it is; nothing about the window.
    nonisolated static func filtered(_ front: LiveFront) -> LiveFront {
        guard blocked(front.app.bundleId) || front.privateWindow else { return front }
        return LiveFront(app: front.app, windowTitle: nil, focusedRole: nil, secureFocus: front.secureFocus, privateWindow: front.privateWindow)
    }

    /// A private window or a blocked app: no elements, text, menus or host. A password field: it and any text over it go.
    nonisolated static func filtered(_ raw: Observation, front: LiveFront?) -> Observation {
        var o = raw
        let sameApp = front.map { $0.app.isSame(as: raw.app) } ?? false
        if raw.blackedOut || blocked(raw.app.bundleId) || (sameApp && front?.privateWindow == true) {
            o.elements = []; o.offscreen = []; o.withheld = []; o.texts = []; o.menus = []; o.recentlyOnScreen = []
            o.pageHost = nil
            o.focusedField = raw.focusedField.map { FocusedField(role: $0.role, secure: $0.secure) }
            o.blackedOut = true
            return o
        }
        let secure = (raw.elements + raw.offscreen).filter(\.secure).map(\.frame)
        func overSecure(_ f: Frame) -> Bool {
            secure.contains { s in f.x < s.x + s.width && s.x < f.x + f.width && f.y < s.y + s.height && s.y < f.y + f.height }
        }
        o.elements = raw.elements.filter { !$0.secure && !overSecure($0.frame) }
        o.offscreen = raw.offscreen.filter { !$0.secure }
        o.withheld = raw.withheld.filter { !$0.secure }
        o.texts = raw.texts.filter { !overSecure($0.frame) }
        if let field = raw.focusedField, field.secure { o.focusedField = FocusedField(role: field.role, label: field.label, secure: true) }
        return o
    }
}
