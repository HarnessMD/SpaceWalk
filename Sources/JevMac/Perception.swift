import AppKit
import ApplicationServices
import Foundation
import JevCore

/// A live element reference for the executor; the id is only meaningful within its snapshot.
public struct ElementRef: @unchecked Sendable {
    public let element: Element
    public let ref: AXUIElement
    public let pid: pid_t
}

public protocol ElementResolving: Sendable {
    func resolve(elementId: String, snapshotId: String) async -> ElementRef?
}

/// Which app is in front, and which is running under a pid. Tests put their own apps here.
public struct AppLookup: Sendable {
    public var frontmost: @Sendable () -> AppIdentity
    public var regularApps: @Sendable () -> [AppIdentity] = { [] }
    public var running: @Sendable (pid_t) -> AppIdentity?

    public init(frontmost: @escaping @Sendable () -> AppIdentity, running: @escaping @Sendable (pid_t) -> AppIdentity?) {
        self.frontmost = frontmost; self.running = running
    }

    public static let live: AppLookup = {
        var lookup = AppLookup(frontmost: { Apps.frontmost() }, running: { pid in
            NSRunningApplication(processIdentifier: pid).flatMap { $0.isTerminated ? nil : AppIdentity(name: $0.localizedName ?? "?", bundleId: $0.bundleIdentifier ?? "", pid: pid) }
        })
        lookup.regularApps = {
            NSWorkspace.shared.runningApplications.compactMap { app in
                guard app.activationPolicy == .regular, !app.isTerminated, let name = app.localizedName else { return nil }
                return AppIdentity(name: name, bundleId: app.bundleIdentifier ?? "", pid: app.processIdentifier)
            }
        }
        return lookup
    }()
}

/// The front or pinned app, its focused field, and the AX walk (Phase 4), cached for `snapshotTtlMs` and
/// invalidated after every action or on app activation / focus change. `warm()` refreshes in the
/// background after an invalidation so a decision reads a snapshot that is already fresh.
public actor MacPerception: Perceiving, ElementResolving {
    private var watching = false
    private var protected = false
    private var lastWindow: AXUIElement?
    private var hardBrowserWindow: AXUIElement?
    private var hardBrowserID = UUID()

    func browserIdentity(_ window: AXUIElement) -> UUID {
        if hardBrowserWindow != window {
            hardBrowserWindow = window
            hardBrowserID = UUID()
        }
        return hardBrowserID
    }
    private var lastTitle: String?
    private var history = RecentScreen()
    private var lastRead = -Double.infinity
    private var cached: Observation?
    // Only a scheduling hint. The walker follows current children from the window,
    // never traversing this handle directly. No page address is retained.
    private struct PageRoot {
        let app: AppIdentity
        let window: AXUIElement
        let root: AXUIElement
        let focus: AXUIElement?
        let addressHash: Int?
        let at: Double

        func valid(for current: AppIdentity, window currentWindow: AXUIElement) -> Bool {
            (Mono.now() - at) * 1000 < Double(Config.snapshotTtlMs) &&
            samePage(as: current, window: currentWindow) && AX.focusedElement(pid: app.pid) == focus
        }

        func samePage(as current: AppIdentity, window currentWindow: AXUIElement) -> Bool {
            app.isSame(as: current) && window == currentWindow &&
            AX.string(root, kAXRoleAttribute) == "AXWebArea" &&
            Browser.address(of: root)?.hashValue == addressHash
        }
    }
    private var pageRoot: PageRoot?
    private var tabLook = false
    private var refs: [String: AXUIElement] = [:]
    private var snapshotFocus: InputFocus?
    /// When the screen was last read, when somebody last asked for a look, and when one last checked for changes.
    private var lookedAt = 0.0, askedAt = 0.0, checkedAt = 0.0
    private var idleLooks: Task<Void, Never>?
    /// The last looks somebody asked for, with their references, for `isSame` and `resolve`. Background reads are left
    /// out: many can come in while a confirmation card is open.
    private var handedOut: [(seen: Observation, refs: [String: AXUIElement], focus: InputFocus?, page: PageRoot?)] = []
    private let log: RunLog?
    private let walk: Bool
    private var warming: Task<Void, Never>?
    private var screen: ScreenReader?
    /// Background reading (`ScreenReader.background`): whether a request runs, whether capture does, and when a look
    /// last needed it.
    private var inRequest = false, capturing = false, neededAt = 0.0, startAgainAt = 0.0
    private var isReading = false, watchesAway = false
    /// Live mode: the screen is read from the moment the talk key goes down, before there is a request (`LiveFeed`).
    private var liveOn = false
    private var onText: (@Sendable (Int) -> Void)?
    /// Grows with every reading that brings new text; `shownText` is what the last look somebody asked for had.
    private var newText = 0, shownText = 0
    /// What the window looked like in the picture `rereadText` took last, and the part of it that was compared.
    private var pictured: (gap: ScreenReader.Gap, hash: Int)?
    private let blackout: Blackout
    private let apps: AppLookup
    /// The app last asked for. The background refresh reads the same one, so a click in another app
    /// does not take away the references a pinned step still needs.
    private var pinned: AppIdentity?
    /// How long reading the pixels took; nil when they were not read.
    public private(set) var lastTextMs: Double?
    public private(set) var lastWalk: (nodes: Int, elements: Int, offscreen: Int, collapsed: Int, truncated: Bool, tookMs: Double)?

    /// - Parameter blackout: apps and windows nothing is read from, by accessibility or from pixels.
    ///   A `screen` brings its own.
    /// - Parameter screen: adds text read from the screen to the element list. Off by default.
    public init(log: RunLog? = nil, walkElements: Bool = true, blackout: Blackout = Blackout(), screen: ScreenReader? = nil, apps: AppLookup = .live) {
        self.apps = apps
        self.screen = screen
        self.blackout = screen?.blackout ?? blackout
        self.log = log
        self.walk = walkElements && AXIsProcessTrusted()
    }

    // A privacy check only reads window metadata and the focused control's subrole.
    private func allowedWindow(_ app: AppIdentity) -> AXUIElement? {
        guard walk, app.pid > 0, !app.bundleId.isEmpty, !Config.denyApps.contains(app.bundleId),
              !blackout.apps.contains(app.bundleId),
              let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              session["CGSSessionScreenIsLocked"] as? Bool != true,
              session[kCGSessionOnConsoleKey as String] as? Bool == true else { return nil }
        let root = AX.app(app.pid)
        guard let window = AX.element(root, kAXFocusedWindowAttribute),
              !isBlackedOut(app, window: window, title: AX.string(window, kAXTitleAttribute)),
              let field = AX.element(root, kAXFocusedUIElementAttribute),
              AX.string(field, kAXRoleAttribute) != nil,
              AX.string(field, kAXSubroleAttribute) != "AXSecureTextField" else { return nil }
        return window
    }

    private func discardView() {
        pageRoot = nil; cached = nil; lastWindow = nil; lastTitle = nil; refs = [:]; snapshotFocus = nil; pictured = nil
        screen?.capture.ring.removeAll(); screen?.reset()
        neededAt = -Double.infinity
    }

    /// Called by the existing listening timer. Recheck even if an app omitted a focus notification.
    public func watchScreen(_ on: Bool) -> Bool {
        let changed = watching != on
        watching = on
        if !on {
            if changed {
                history = RecentScreen()
                protected = false
                discardView()
                warming?.cancel()
            }
            return false
        }
        history.expire()
        let wasProtected = protected
        let front = apps.frontmost()
        guard let window = allowedWindow(front) else {
            protected = true
            if !wasProtected || changed { discardView() }
            return true
        }
        protected = false
        // Recover if the application missed a change notification. Refresh a stationary view
        // before its history expires, so it can still be referred to just after a switch.
        if !inRequest, changed || wasProtected || lastWindow.map({ !CFEqual(window, $0) }) != false
            || cached?.app.isSame(as: front) != true || Mono.now() - lookedAt >= 115 {
            cached = nil
            refresh()
        }
        return protected
    }

    public func prepareFirstLook(app: AppIdentity?) async {
        let front = apps.frontmost()
        guard watching, !protected, let cached, cached.app.isSame(as: front),
              app?.isSame(as: front) != false, let lastWindow,
              let window = allowedWindow(front), CFEqual(lastWindow, window),
              AX.string(window, kAXTitleAttribute) == lastTitle,
              (Mono.now() - cached.takenAt) * 1000 < Double(Config.snapshotTtlMs) else { cached = nil; return }
        pinned = app
    }

    public func recentScreen(for words: String) async -> [String] {
        guard watching, inRequest, !protected, allowedWindow(apps.frontmost()) != nil else { return [] }
        return history.context(for: words)
    }

    public func regularApps() async -> [AppIdentity] { apps.regularApps() }

    /// Launching or quitting by bundle id needs no window contents or element references.
    public func observeApp(_ pinned: AppIdentity?) async -> Observation {
        if let pinned, apps.running(pinned.pid)?.isSame(as: pinned) != true { return .unavailable(pinned) }
        return Observation(snapshotId: Ident.make("s"), takenAt: Mono.now(), app: pinned ?? apps.frontmost(),
                           focusedField: nil, elements: [], truncated: false, tookMs: 0)
    }

    public func observe() async -> Observation { await observe(app: nil) }

    public func observe(app pinned: AppIdentity?) async -> Observation {
        if pinned != self.pinned { self.pinned = pinned; pageRoot = nil; cached = nil }
        if let c = cached, Browser.isBrowser(c.app.bundleId) {
            if let pageRoot {
                let current = pinned ?? apps.frontmost()
                if !current.isSame(as: c.app) || AX.focusedWindow(AX.app(current.pid)) != pageRoot.window ||
                    !pageRoot.samePage(as: current, window: pageRoot.window) {
                    changedWindow()
                }
            }
            let hint = PageHint(PageRead.request)
            let missing = hint.target != nil && !c.elements.prefix(Config.maxElementsInState).contains { hint.matches($0.text) }
            if hint.tabs != tabLook || (missing && (c.truncated || c.elements.count > Config.maxElementsInState)) {
                cached = nil
            }
        }
        let seen = current()
        shownText = newText
        wantText()
        askedAt = Mono.now()
        if handedOut.last?.seen.snapshotId != seen.snapshotId { handedOut = handedOut.suffix(7) + [(seen, refs, snapshotFocus, pageRoot)] }
        return seen
    }

    private func current() -> Observation {
        if let c = cached, (Mono.now() - c.takenAt) * 1000 < Double(Config.snapshotTtlMs) { return c }
        return snapshot()
    }

    public func isSame(_ id: String, in snapshotId: String, as other: String, in otherSnapshotId: String) async -> Bool {
        func ref(_ id: String, _ snapshotId: String) -> AXUIElement? { handedOut.last { $0.seen.snapshotId == snapshotId }?.refs[id] }
        let a = ref(id, snapshotId), b = ref(other, otherSnapshotId)
        let same = a.flatMap { a in b.map { CFEqual(a, $0) } }
        // An app that hands out a new reference on every look would have its steps refused, so count them.
        log?.log("same_element", ["same": .bool(same == true), "known": .bool(same != nil)])
        return same == true
    }

    private func snapshot() -> Observation {
        let previousPage = pageRoot
        pageRoot = nil
        let t0 = Mono.now()
        lookedAt = t0
        AX.callCount = 0
        let front = apps.frontmost()
        if watching {
            protected = allowedWindow(front) == nil
            if protected { discardView(); return .unavailable(pinned ?? front) }
        }
        // A pid can be used again by another app, so the bundle must match too.
        if let pinned, apps.running(pinned.pid)?.isSame(as: pinned) != true {
            let obs = Observation.unavailable(pinned)
            cached = obs; refs = [:]; snapshotFocus = nil; lastWalk = nil; lastTextMs = nil; screen?.forget()
            return obs
        }
        let app = pinned ?? front
        // The window that is checked is the window that is walked, even if the focus moves in between.
        let window = app.pid > 0 ? AX.focusedWindow(AX.app(app.pid)) : nil
        let title = window.flatMap { AX.string($0, kAXTitleAttribute) }
        if watching {
            guard let window, let safe = allowedWindow(app), CFEqual(window, safe) else {
                discardView()
                return .unavailable(app)
            }
        }
        if isBlackedOut(app, window: window, title: title) {
            // Blacked out: say which app is in front, and nothing about what it shows.
            var obs = Observation(snapshotId: Ident.make("s"), takenAt: Mono.now(), app: app, focusedField: nil, elements: [], truncated: false, tookMs: (Mono.now() - t0) * 1000)
            obs.blackedOut = true
            if app.pid > 0, app.bundleId != Config.lockScreenBundleId, let field = AX.focusedField(pid: app.pid) {
                obs.focusedField = FocusedField(role: field.role, secure: field.secure)
            }
            cached = obs; refs = [:]; snapshotFocus = nil; lastWalk = nil; lastTextMs = nil; screen?.forget()
            return obs
        }
        let field = app.pid > 0 ? AX.focusedField(pid: app.pid) : nil
        var elements: [Element] = [], offscreen: [Element] = [], withheld: [Element] = [], texts: [TextLine] = [], truncated = false
        var newRefs: [String: AXUIElement] = [:]
        if walk, app.pid > 0, !Config.denyApps.contains(app.bundleId) {
            tabLook = PageHint(PageRead.request).tabs
            let r = window.map { window in
                let page = previousPage.flatMap { $0.valid(for: app, window: window) ? $0.root : nil }
                return AXWalker.walk(pid: app.pid, window: window, cachedPage: page)
            } ?? AXWalker.Result()
            if let window, let root = r.pageRoot {
                pageRoot = PageRoot(app: app, window: window, root: root, focus: AX.focusedElement(pid: app.pid),
                                    addressHash: Browser.address(of: root)?.hashValue, at: t0)
            }
            elements = r.elements; offscreen = r.offscreen; withheld = r.withheld; texts = r.texts; truncated = r.truncated; newRefs = r.refs
            if let merged = screen?.merge(r, window: "\(app.pid)|\(title ?? "")", pid: app.pid, inFront: app.pid == front.pid) {
                elements = merged.elements; withheld = merged.withheld; newRefs = merged.refs; lastTextMs = merged.ocrMs
            }
            lastWalk = (r.nodes, r.elements.count, r.offscreen.count, r.collapsed, r.truncated, r.tookMs)
            log?.log("walk", ["nodes": .number(Double(r.nodes)), "elements": .number(Double(r.elements.count)), "offscreen": .number(Double(r.offscreen.count)),
                              "continued_after": .string(r.continuedAfter ?? "none"), "target_ms": .number(r.targetMs ?? -1),
                              "cut": .string(r.cutReason ?? (r.truncated ? "elements" : "none")), "first_page_control_ms": .number(r.firstPageControlMs ?? -1),
                              "collapsed": .number(Double(r.collapsed)), "truncated": .bool(r.truncated), "took_ms": .number(r.tookMs)])
        } else { screen?.forget() }
        let host: String? = Browser.isBrowser(app.bundleId) ? Browser.currentURL(pid: app.pid).flatMap { URL(string: $0)?.host?.replacingOccurrences(of: "www.", with: "") } : nil
        // Only enabled commands enter the snapshot. The executor checks again at press time.
        var menus: [MenuItem] = []
        if walk, app.pid > 0, !Config.denyApps.contains(app.bundleId) {
            for (i, e) in MenuBar.entries(pid: app.pid).enumerated() { menus.append(MenuItem(id: String(format: "m%02d", i + 1), path: e.title)) }
        }
        var obs = Observation(snapshotId: Ident.make("s"), takenAt: Mono.now(), app: app, focusedField: field,
                              elements: elements, offscreen: offscreen, withheld: withheld, pageHost: host, menus: menus, truncated: truncated, tookMs: (Mono.now() - t0) * 1000)
        obs.texts = texts
        log?.recordSnapshot(axCalls: AX.callCount)
        if watching, app.isSame(as: front) {
            guard let window, let current = allowedWindow(app), CFEqual(window, current),
                  apps.frontmost().isSame(as: app), title == AX.string(current, kAXTitleAttribute) else {
                discardView()
                return .unavailable(app)
            }
            lastWindow = window; lastTitle = title
            history.remember(obs)
        }
        cached = obs
        refs = newRefs
        snapshotFocus = window.map { InputFocus(window: $0, keyboard: AX.focusedElement(pid: app.pid)) }
        return obs
    }

    private nonisolated func isBlackedOut(_ app: AppIdentity, window: AXUIElement?, title: String?) -> Bool {
        // Only a browser's private window needs the window list: its own title may not give it away.
        let listed = Browser.isBrowser(app.bundleId) ? ScreenCapture.titles(pid: app.pid, at: window.flatMap(AX.frame)) : []
        return blackout.covers(app: app, title: title, listed: listed, english: Browser.isBrowser(app.bundleId) && Browser.isEnglish(app.bundleId, pid: app.pid))
    }

    func focus(in snapshot: String) -> InputFocus? {
        handedOut.last { $0.seen.snapshotId == snapshot }?.focus
    }

    /// A new tab can have the same title and frame. Even then, the next selection must
    /// come from a new walk and must not use pixels from the previous tab.
    func changedWindow() {
        handedOut.removeAll { Browser.isBrowser($0.seen.app.bundleId) }
        discardView()
    }

    public func invalidate() async {
        pageRoot = nil; cached = nil
    }

    // MARK: text in the background

    static let captureIdleS = 30.0

    public func readText(_ on: Bool) async {
        guard screen?.background == true, on != inRequest else { return }
        inRequest = on
        idleLooks?.cancel()
        idleLooks = !on ? nil : Task { [weak self] in
            while true {
                try? await Task.sleep(for: .seconds(Self.idleLookS))
                guard !Task.isCancelled, let self else { return }
                await self.idleLook()
            }
        }
        if !on {
            handedOut = []; pinned = nil
            if watching { cached = nil; refresh() }
            else if !liveOn { discardView() }
        }
    }

    private var readingEnabled: Bool { watching ? !protected : inRequest || liveOn }

    /// Live mode on or off: while on, the front window is walked and its gaps read before any request asks.
    public func live(_ on: Bool) {
        guard on != liveOn else { return }
        liveOn = on
        if on { wantText() } else if !inRequest && !watching { discardView() }
    }

    /// Called with the number of lines after each reading of pixels that brought new text (live mode's OCR source).
    public func setOnText(_ handler: (@Sendable (Int) -> Void)?) { onText = handler }

    /// The current look for live mode's store: the cached one while younger than `maxAgeMs`, else a new walk. It is not
    /// handed out, so the element ids a request holds stay as they are; a request that asks next gets this look from the cache.
    public func peek(maxAgeMs: Double = Double(Config.snapshotTtlMs)) -> Observation {
        if let c = cached, (Mono.now() - c.takenAt) * 1000 >= maxAgeMs { cached = nil }
        let seen = current()
        wantText()
        return seen
    }

    /// Whether nothing may be read from this window: a blocked app or a private browser window.
    public nonisolated func isPrivate(_ app: AppIdentity, window: AXUIElement?, title: String?) -> Bool {
        Config.denyApps.contains(app.bundleId) || blackout.apps.contains(app.bundleId) || isBlackedOut(app, window: window, title: title)
    }

    /// Start capture only where accessibility leaves a gap.
    private func wantText() {
        guard let screen, screen.background, readingEnabled, screen.gap != nil else { return }
        neededAt = Mono.now()
        // Only looked up, never asked for: macOS shows its question when capture starts without it.
        guard !capturing, neededAt >= startAgainAt, Permissions.screenRecording() == .authorized else { readNext(); return }
        capturing = true
        stopWhenAway()
        screen.capture.onFrame.withLock { $0 = { [weak self] in Task { await self?.readNext() } } }
        Task {
            do { try await screen.capture.start() } catch { log?.log("screen_text", ["capture": "failed"]) }
            while screen.capture.isRunning, isWanted { try? await Task.sleep(for: .milliseconds(100)) }
            // It failed, or macOS ended it.
            if !screen.capture.isRunning { startAgainAt = Mono.now() + Self.captureIdleS }
            await screen.capture.stop()
            capturing = false
            if isWanted { wantText() } else { self.screen?.forget() }
        }
    }

    /// Nothing is captured while the screen is locked or asleep, or another user has it, whatever the request does.
    /// The next request may start it again.
    private func stopWhenAway() {
        guard !watchesAway else { return }
        watchesAway = true
        let stop: @Sendable (Notification) -> Void = { [weak self] _ in Task { await self?.stopForSleep() } }
        for name in [NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: nil, using: stop)
        }
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: nil, using: stop)
    }

    private func stopForSleep() async {
        _ = watchScreen(false)
        await readText(false)
    }

    private var isWanted: Bool {
        readingEnabled && (watching ? screen?.gap != nil : Mono.now() - neededAt < Self.captureIdleS)
    }

    private func readNext() {
        guard capturing, readingEnabled, !isReading, let screen, let next = screen.next() else { return }
        if watching {
            guard Mono.now() - lastRead >= 1 else { return }
            let front = apps.frontmost()
            guard front.pid == next.gap.pid, let lastWindow, let window = allowedWindow(front),
                  CFEqual(window, lastWindow), AX.string(window, kAXTitleAttribute) == lastTitle else {
                discardView()
                return
            }
            lastRead = Mono.now()
        }
        isReading = true
        Task.detached(priority: .userInitiated) { [weak self, accurate = screen.accurate] in
            let reading = ScreenReader.read(next.frame, next.gap, accurate: accurate, last: next.last)
            await self?.finished(reading)
        }
    }

    private func finished(_ reading: ScreenReader.Reading?) {
        isReading = false
        guard let reading else { return }
        keep(reading)
        // A newer frame may have come in meanwhile, or a look at another window.
        readNext()
    }

    private func keep(_ reading: ScreenReader.Reading) {
        guard capturing, readingEnabled, screen?.finish(reading) == true else { return }
        newText += 1; cached = nil
        if watching && !inRequest { refresh() }
        onText?(reading.lines.count)
        log?.log("screen_text", ["lines": .number(Double(reading.lines.count)), "took_ms": .number(reading.ms), "age_ms": .number((Mono.now() - reading.takenAt) * 1000)])
    }

    public func screenText() async -> ScreenText {
        if newText != shownText { return .new }
        guard capturing, inRequest, let screen, screen.gap != nil else { return .none }
        // The newest frame has been read and brought nothing new.
        return !isReading && screen.capture.ring.latest != nil && screen.next() == nil ? .none : .pending
    }

    public func windowPicture(new: Bool) async -> Int? {
        guard new else { return pictured?.hash }
        // The same part of the screen as before, or the two could not be compared.
        guard capturing, inRequest, let reader = screen, let gap = pictured?.gap, let picture = await reader.capture.picture() else { return nil }
        return await Task.detached(priority: .userInitiated) { FramePixels(picture)?.hash(gap.frame, except: gap.shields) }.value
    }

    public func rereadText() async {
        pictured = nil
        if watching {
            guard !protected, !isReading, Mono.now() - lastRead >= 1,
                  let window = allowedWindow(apps.frontmost()), let lastWindow, CFEqual(window, lastWindow) else { return }
            lastRead = Mono.now()
        }
        guard let reader = screen, reader.background else { return }
        let previous = watching ? reader.reading : nil
        screen?.startOver(); cached = nil
        guard capturing, inRequest, let gap = reader.gap, let picture = await reader.capture.picture() else { return }
        let reading = await Task.detached(priority: .userInitiated) { ScreenReader.read(picture, gap, accurate: reader.accurate, last: previous) }.value
        if let reading { pictured = (gap, reading.screen); keep(reading) }
    }

    public func under(_ point: ScreenPoint, in app: AppIdentity) async -> UnderPoint {
        guard walk, let window = AX.focusedWindow(AX.app(app.pid)) else { return .unreadable }
        // SpaceWalk's own windows are left out here and seen by the second check.
        guard apps.frontmost().isSame(as: app), ScreenCapture.topWindow(at: point)?.pid == app.pid else { return .otherWindow }
        var found: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &found) == .success else { return .unreadable }
        var node = found, names: [String] = []
        for _ in 0..<32 {
            guard let n = node, let role = AX.string(n, kAXRoleAttribute) else { return .unreadable }
            // The focused window can be a sheet, so it is compared before the role.
            if CFEqual(n, window) {
                // Unknown is not "no": that would let the pointer press a spot another click may already have reached.
                guard let arrives = AppClick.mayArrive(in: app) else { return .unreadable }
                return .nothingToPress(label: names.joined(separator: " "), takesClicks: arrives)
            }
            if role == kAXWindowRole { return .otherWindow }
            if AXWalker.alwaysPressable.contains(role) || AXWalker.textRoles.contains(role) || role == kAXRowRole || role == kAXCellRole { return .control }
            names += [AX.string(n, kAXTitleAttribute), AX.string(n, kAXDescriptionAttribute), role == kAXStaticTextRole ? AX.string(n, kAXValueAttribute) : nil]
                .compactMap { $0 }.filter { !$0.isEmpty }
            node = AXHitTester.parent(n)
        }
        return .unreadable
    }

    public func frontPid() async -> Int32 { apps.frontmost().pid }

    /// Reads the top menus' own item titles, enabled or not (Finder's Back is disabled with no history, and is still
    /// Finder's): never a submenu, a window title or a file name.
    public func menuPath(titled title: String, in app: AppIdentity) async -> String? {
        guard app.pid > 0, let bar = AX.element(AX.app(app.pid), kAXMenuBarAttribute) else { return nil }
        for top in AX.children(bar).dropFirst() {   // the Apple menu is first
            let name = MenuBar.clean(AX.string(top, kAXTitleAttribute))
            guard !name.isEmpty, !MenuBar.skippedMenus.contains(name.lowercased()) else { continue }
            for menu in AX.children(top) where AX.children(menu).contains(where: { MenuBar.clean(AX.string($0, kAXTitleAttribute)).lowercased() == title.lowercased() }) {
                return name + " › " + title
            }
        }
        return nil
    }

    /// The supported browser whose window is nearest the front (windows are listed front to back), else the default
    /// browser when it is supported and not running. Only owners and layers are read, never window titles.
    public func browser() async -> (app: AppIdentity, running: Bool)? {
        let supported = BrowserEditWorkflow.browsers
        let running = NSWorkspace.shared.runningApplications.filter { supported.contains($0.bundleIdentifier ?? "") && !$0.isTerminated }
        if !running.isEmpty {
            let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
            let order: [pid_t] = windows.compactMap {
                ($0[kCGWindowLayer as String] as? Int) == 0 ? ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value : nil
            }
            let rank = { (app: NSRunningApplication) in order.firstIndex(of: app.processIdentifier) ?? Int.max }
            guard let pick = running.min(by: { rank($0) < rank($1) }) else { return nil }
            return (AppIdentity(name: pick.localizedName ?? "", bundleId: pick.bundleIdentifier ?? "", pid: pick.processIdentifier), true)
        }
        guard let web = URL(string: "https://example.com"), let url = NSWorkspace.shared.urlForApplication(toOpen: web),
              let id = Bundle(url: url)?.bundleIdentifier, supported.contains(id) else { return nil }
        let name = url.deletingPathExtension().lastPathComponent
        return (AppIdentity(name: name, bundleId: id, pid: 0), false)
    }

    static let fingerprintNodes = 250, fingerprintMs = 60.0

    /// Breadth first, so it sees a new window, sheet, page or row sooner than a change deep inside one. The
    /// same rules as a look decide what may be read, and only the hash leaves here.
    public func fingerprint(app pinned: AppIdentity?) async -> Int? {
        // Whoever asks is waiting for the screen to go quiet and will look then. A background refresh now would
        // hold this one up, and on a heavy page be out of date before it is read.
        if watching, allowedWindow(apps.frontmost()) == nil { return nil }
        if watching, let pinned, allowedWindow(pinned) == nil { return nil }
        warming?.cancel()
        checkedAt = Mono.now()
        let t0 = Mono.now(), app = pinned ?? apps.frontmost()
        // A pid can be used again by another app, as in `snapshot`.
        if let pinned, apps.running(pinned.pid)?.isSame(as: pinned) != true { return nil }
        guard walk, app.pid > 0, !Config.denyApps.contains(app.bundleId), let window = AX.focusedWindow(AX.app(app.pid)) else { return nil }
        let title = AX.string(window, kAXTitleAttribute)
        guard !isBlackedOut(app, window: window, title: title) else { return nil }
        var hasher = Hasher()
        hasher.combine(app.pid); hasher.combine(title)
        if let field = AX.focusedField(pid: app.pid) { hasher.combine(field.role); hasher.combine(field.label); hasher.combine(field.valuePreview) }
        let tree = LiveAXTree()
        var queue = [window], next = 0
        while next < queue.count, next < Self.fingerprintNodes {
            // A partial one would differ from the last by where it stopped, not by what is on the screen.
            guard (Mono.now() - t0) * 1000 < Self.fingerprintMs else { return nil }
            defer { next += 1 }
            guard let (node, children) = tree.read(queue[next]) else { continue }
            hasher.combine(node.role); hasher.combine(node.title); hasher.combine(node.description); hasher.combine(node.value); hasher.combine(node.enabled)
            if let f = node.frame { hasher.combine(f.x); hasher.combine(f.y); hasher.combine(f.width); hasher.combine(f.height) }
            hasher.combine(children.count)
            if queue.count < Self.fingerprintNodes { queue += children }
        }
        return hasher.finalize()
    }

    /// Invalidate and refresh in the background (observer-driven, plan section 5).
    public func warm() {
        pageRoot = nil; cached = nil
        warming?.cancel()
        warming = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))   // let the UI settle after the event
            guard !Task.isCancelled, let self else { return }
            await self.refresh()
        }
    }

    private func refresh() {
        guard inRequest || watching || screen?.background != true else { return }
        _ = current()
        if watching { wantText() }
    }

    static let idleLookS = 5.0

    /// Not every app reports its changes, so a request looks again when nothing else has for a while.
    private func idleLook() { if Mono.now() - lookedAt >= Self.idleLookS * 0.9 { lookAgain(events: 0) } }

    /// After small changes (`PerceptionWatcher`): the last look is out of date. The screen is read only while a request
    /// runs, and not while a step is about to run or the loop waits for the screen to go quiet: a read would hold
    /// them up, and both look for themselves.
    /// - Returns: how long the read took, in ms.
    @discardableResult
    func lookAgain(events: Int) -> Double {
        cached = nil
        let now = Mono.now()
        guard watching || (inRequest && now - askedAt > 1 && now - checkedAt > 0.3) else { return 0 }
        refresh()
        let took = (Mono.now() - now) * 1000
        log?.log("look_again", ["events": .number(Double(events)), "took_ms": .number(took)])
        return took
    }

    /// Only in a look that was handed out: a background read in between has its own ids and must not stop a step.
    public func resolve(elementId: String, snapshotId: String) async -> ElementRef? {
        guard let look = handedOut.last(where: { $0.seen.snapshotId == snapshotId }), let ref = look.refs[elementId],
              let e = (look.seen.elements + look.seen.offscreen).first(where: { $0.id == elementId })
        else { return nil }
        if Browser.isBrowser(look.seen.app.bundleId) {
            guard !e.secure, let window = look.focus?.window,
                  look.page?.samePage(as: look.seen.app, window: window) != false,
                  !isBlackedOut(look.seen.app, window: window, title: AX.string(window, kAXTitleAttribute)),
                  let live = LiveAXTree().read(ref), live.node.enabled,
                  live.node.subrole != "AXSecureTextField",
                  AX.normalizeRole(live.node.role, subrole: live.node.subrole) == e.role else { return nil }
            if !e.text.isEmpty, e.fromPixels != true {
                let label = AXWalker.label(for: live.node, children: live.children, in: LiveAXTree())
                guard label.prefix(Config.maxElementTextChars) == e.text else { return nil }
            }
        }
        return ElementRef(element: e, ref: ref, pid: look.seen.app.pid)
    }
}

/// Keeps perception warm: app activation and AX focus/window notifications on the frontmost app
/// trigger a background refresh. Main-thread only (AXObserver needs the main run loop).
///
/// Titles, values, layout, menus and scrolling change far more often, 20 times a second on a busy test page. They are
/// joined: one refresh at most every second, and never more than a tenth of the time spent reading. It hears that
/// something changed, never what. Web pages report no change of plain text, so a look still goes out of date by itself.
///
/// One per app run. Two, each refreshing its own perception, read a heavy page twice at the same time and
/// made both reads slower.
@MainActor
public final class PerceptionWatcher {
    private let perception: MacPerception
    private let others: [MacPerception]
    private lazy var app = AppObserver(Self.bigChanges + Self.pageChanges + Self.smallChanges) { [weak self] name in
        if Self.pageChanges.contains(name) {
            guard Browser.isBrowser(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "") else { return }
            Task { await self?.pageChanged() }
        } else if Self.smallChanges.contains(name) { self?.smallChange() }
        else { Task { await self?.changed() } }
    }
    private var tokens: [NSObjectProtocol] = []
    private var scrolls: Any?
    private var changes = 0
    private var joining: Task<Void, Never>?
    static let bigChanges = [kAXFocusedWindowChangedNotification, kAXFocusedUIElementChangedNotification, kAXWindowCreatedNotification]
    static let pageChanges = [kAXSelectedChildrenChangedNotification, "AXLoadComplete"]
    static let smallChanges: Set<String> = [kAXTitleChangedNotification, kAXValueChangedNotification, kAXLayoutChangedNotification,
                                            kAXRowCountChangedNotification, kAXMenuOpenedNotification, kAXMenuClosedNotification]

    /// - Parameters:
    ///   - perception: refreshed after each change.
    ///   - others: told that their last look is out of date. They read the screen when they are next asked.
    public init(perception: MacPerception, others: [MacPerception] = []) { self.perception = perception; self.others = others }

    public var onFocusChange: (() -> Void)?

    private func pageChanged() async {
        // A load or selection change needs a fresh walk. In-flight clicks recheck the live control.
        for other in others { await other.invalidate() }
        await perception.warm()
    }

    private func changed() async {
        onFocusChange?()
        for other in others { await other.invalidate() }
        await perception.warm()
    }

    /// Runs for every notification, so it only counts.
    private func smallChange() {
        changes += 1
        guard joining == nil else { return }
        joining = Task { [weak self] in
            while let self, self.changes > 0, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(150))   // let the burst go on
                let events = self.changes
                self.changes = 0
                for other in self.others { await other.invalidate() }
                let took = await self.perception.lookAgain(events: events)
                try? await Task.sleep(for: .milliseconds(Int(max(850, took * 9))))
            }
            self?.joining = nil
        }
    }

    public func start() {
        // No notification says that a page scrolled. This needs no permission and only counts too.
        scrolls = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { [weak self] _ in
            MainActor.assumeIsolated { self?.smallChange() }
        }
        let nc = NSWorkspace.shared.notificationCenter
        RecentApps.record(NSWorkspace.shared.frontmostApplication)
        tokens.append(nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            let pid = (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier ?? 0
            Task { @MainActor in
                RecentApps.record(NSRunningApplication(processIdentifier: pid))
                self?.app.attach(pid: pid)
                await self?.changed()
            }
        })
        app.attach(pid: NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0)
    }

    public func stop() {
        tokens.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        tokens = []
        if let scrolls { NSEvent.removeMonitor(scrolls) }
        scrolls = nil
        joining?.cancel()
        app.detach()
    }
}
