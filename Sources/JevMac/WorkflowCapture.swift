import AppKit
import Carbon.HIToolbox
import JevCore

public struct WorkflowStep: Codable, Sendable {
    public let time: Date
    public let input: DecisionBatch
    public let kind: String
    public let control: String
    public let candidateID: String?
    public let text: String?
    public let length: Int?
}

/// What the person typed, in memory only and never saved, so that a label repeating it can be masked.
private struct TypedText {
    private var lines: [String] = []        // finished edits
    private var runs = Set<String>()        // every three words in a row
    private var open: [String] = []         // the edit still going on
    private var openRuns = Set<String>()
    private var openIsShown = false         // it is part of the request, which is saved anyway

    private static func plain(_ text: String) -> String {
        text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
    }

    private static func runs(_ text: String) -> [String] {
        let words = text.split(separator: " ")
        return words.count < 3 ? [] : (0...(words.count - 3)).map { words[$0..<($0 + 3)].joined(separator: " ") }
    }

    /// Everything typed so far in the current edit.
    mutating func update(_ text: String, inRequest: Bool) {
        let new = text.split(whereSeparator: \.isNewline).map { Self.plain(String($0)) }.filter { !$0.isEmpty }
        // Emptied or replaced: the app may already show the old text in a list.
        if !open.allSatisfy({ old in new.contains { $0.hasPrefix(old) || old.hasPrefix($0) } }) { close() }
        open = new
        openRuns = Set(new.flatMap(Self.runs))
        openIsShown = inRequest
    }

    /// - Parameter more: keys were pressed after the last look, so there is more text than we saw.
    mutating func close(more: Bool = false) {
        if more || !openIsShown { lines += open; runs.formUnion(openRuns) }
        open = []; openRuns = []; openIsShown = false
    }

    /// The label holds a line that was typed, or three typed words in a row, or is itself a piece of a typed line.
    /// The last word may be cut off on either side: apps shorten titles, and a look can be a few keys behind.
    func isRepeated(in label: String) -> Bool {
        let name = Self.plain(label)
        guard !name.isEmpty else { return false }
        if Self.runs(name).contains(where: { runs.contains($0) || (!openIsShown && openRuns.contains($0)) }) { return true }
        return (openIsShown ? lines : lines + open).contains { line in
            let ascii = line.utf8.allSatisfy { $0 < 128 }
            if ascii, line.count < 3 { return " \(name) ".contains(" \(line) ") }
            return (ascii ? " \(name)".contains(" \(line)") : name.contains(line))
                || (name.count >= 3 && line.hasPrefix(name))
                || (name.contains(" ") && " \(line)".contains(" \(name)"))
        }
    }
}

/// A separate, watch-only process owns this object. No screen reader, run log or action runner.
@MainActor
public final class WorkflowCapture {
    private static let blocked = Set((Array(Config.denyApps) + Array(Config.browserBundleIds)
        + Array(Blackout.defaultApps)).map { $0.lowercased() })
        .union(LockedListGate.messagingApps).union(LockedListGate.shellApps)
        .union(LockedListGate.systemApps).union(LockedListGate.browserApps)
        .union(LockedListGate.editorsWithTerminal)

    /// The browsers whose private windows we can tell apart: Safari's say "Private Browsing", Chrome's "(Incognito)".
    /// Every other browser stays blocked.
    private static let browsers: Set<String> = ["com.apple.safari", "com.google.chrome"]
    private static func isBrowser(_ bundleId: String) -> Bool { browsers.contains(bundleId.lowercased()) }

    /// Mail and chat on the web, by domain. The social sites are here because chats open on top of their other pages.
    private static let mailAndChat: Set<String> = [
        "gmail.com", "outlook.com", "outlook.live.com", "fastmail.com", "hey.com", "tuta.com", "whatsapp.com", "slack.com", "messenger.com", "voice.google.com",
        "discord.com", "telegram.org", "t.me", "signal.org", "zoom.us", "facebook.com", "instagram.com", "linkedin.com", "x.com", "twitter.com",
        "snapchat.com", "web.wechat.com", "wx.qq.com", "app.element.io", "frontapp.com",
    ]
    /// As part of a host (mail.google.com, teams.microsoft.com), of a path (icloud.com/mail) or after the # (example.com/#inbox).
    private static let mailAndChatWords: Set<String> = [
        "mail", "webmail", "email", "outlook", "owa", "inbox", "chat", "teams", "message", "messages", "messaging", "messenger", "dm", "direct",
    ]

    /// Chrome signs its ordinary windows "… - Google Chrome", with " - Profile" after it when there are several.
    /// Guest and Isolated windows add "(Guest)" or "(Isolated)" instead, so anything else after it counts as private.
    static func chromeSigned(_ title: String) -> Bool {
        guard let sign = title.range(of: "Google Chrome", options: .backwards) else { return false }
        let rest = title[sign.upperBound...]
        return rest.isEmpty || rest.hasPrefix(" - ")
    }

    /// A web page that may be recorded: its address can be read, and it is not mail or chat.
    static func isOrdinary(page address: String) -> Bool {
        guard let url = URL(string: address), let host = url.host()?.lowercased(), !host.isEmpty else { return false }
        if url.scheme == "chrome" { return ["newtab", "new-tab-page"].contains(host) }
        guard ["http", "https"].contains(url.scheme), !mailAndChat.contains(where: { host == $0 || host.hasSuffix("." + $0) }) else { return false }
        let fragment = (url.fragment ?? "").lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted)
        return mailAndChatWords.isDisjoint(with: host.components(separatedBy: ".") + url.pathComponents.map { $0.lowercased() } + fragment)
    }

    /// Where a browser window shows web pages, or nil when one of them may not be recorded. There can be several: a
    /// side panel, or two tabs next to each other.
    private static func pages(in window: AXUIElement) -> [Frame]? {
        var queue = [window], next = 0, found: [Frame] = []
        while next < queue.count {
            guard next < 1500 else { return nil }   // not all of it was seen
            let el = queue[next]; next += 1
            switch AX.string(el, kAXRoleAttribute) {
            case "AXWebArea":
                guard let address = Browser.address(of: el), isOrdinary(page: address), let frame = AX.frame(el) else { return nil }
                found.append(frame)
            case nil: return nil
            case kAXRadioButtonRole, kAXButtonRole, kAXTextFieldRole, kAXStaticTextRole, kAXImageRole, kAXMenuRole: break   // holds no page
            default: queue += AX.children(el)
            }
        }
        return found.isEmpty ? nil : found
    }

    /// Every app macOS lists as able to open web links: browsers that are on none of our lists.
    private static var webApps = Set<String>()
    private static func findWebApps() {
        webApps = Set(NSWorkspace.shared.urlsForApplications(toOpen: URL(string: "https://example.com")!)
            .compactMap { Bundle(url: $0)?.bundleIdentifier?.lowercased() })
    }

    /// The open apps that may be recorded.
    public static func openApps() -> [NSRunningApplication] {
        findWebApps()
        return NSWorkspace.shared.runningApplications.filter { allowed($0) }
    }

    private static func allowed(_ app: NSRunningApplication) -> Bool {
        // Every Mac has a browser, so an empty list means macOS did not answer: then nothing is allowed.
        guard let id = app.bundleIdentifier?.lowercased(), !id.isEmpty, !webApps.isEmpty else { return false }
        guard app.activationPolicy == .regular, app.processIdentifier != getpid() else { return false }
        return isBrowser(id) || !blocked.contains(id) && !id.hasPrefix("com.jetbrains.")
            // A web page saved as an app carries its browser's id: com.google.Chrome.app.<id>.
            && !webApps.union(LockedListGate.browserApps).contains { id == $0 || id.hasPrefix($0 + ".") }
    }

    private struct Context {
        let app: AppIdentity
        let window: AXUIElement
        let focus: AXUIElement?
        let title: String
        func matches(_ other: Self) -> Bool {
            app.isSame(as: other.app) && CFEqual(window, other.window) && title == other.title
        }
        /// The title may differ: some apps name the window after the first line that is typed.
        func sameField(_ other: Self) -> Bool {
            guard let focus, let field = other.focus else { return false }
            return app.isSame(as: other.app) && CFEqual(window, other.window) && CFEqual(focus, field)
        }
    }
    private struct Look {
        let context: Context
        let input: DecisionBatch
        let completed: TimeInterval
        let value: String?
        /// When the app, or the person's own input, was first heard to change something after this look began.
        var changed: TimeInterval?
        /// Whether the screen was still like this at that time, as far as we can tell.
        func stands(at time: TimeInterval) -> Bool {
            time - completed < 1 || (time - completed < 6 && (changed ?? .infinity) >= time)
        }
    }
    private let perception = MacPerception()
    private let selected: [NSRunningApplication]
    private let request: String
    private let update: ([WorkflowStep]) -> Void
    private var steps: [WorkflowStep] = []
    private var monitor: Any?
    private var looking: Task<Void, Never>?, idle: Task<Void, Never>?, pause: Task<Void, Never>?
    private var activation: NSObjectProtocol?
    private lazy var app = AppObserver(PerceptionWatcher.bigChanges + PerceptionWatcher.smallChanges) { [weak self] _ in self?.changed() }
    private var lookWanted = false
    /// The first change heard since the look that is under way began.
    private var changedMeanwhile: TimeInterval?
    private var switchedAt: TimeInterval = 0
    private var last: Look?
    private var edit: Look? { didSet { if edit == nil { typed.close() } } }
    private var editLength = 0
    /// Nothing was typed for a second: the next look ends the edit.
    private var typingPaused = false
    private var scrolling = Date.distantPast
    private var originalLabels = Set<String>()
    private var typed = TypedText()
    private var typing = false
    /// The field that got keys whose text we have not read yet.
    private var pending: AXUIElement?
    /// Something was typed that we never read, so we can't tell which text repeats it.
    private var missedText = false
    /// Roles whose name comes from the app. Rows, links and plain text can hold what the person wrote.
    private static let controls: Set<String> = ["button", "checkbox", "radio", "popupbutton", "menubutton", "menuitem", "menubaritem", "tab",
        "switch", "slider", "incrementor", "disclosuretriangle", "textfield", "textarea", "searchfield", "combobox"]

    public init(request: String, selected: [NSRunningApplication], update: @escaping ([WorkflowStep]) -> Void) {
        Self.findWebApps()
        self.request = Self.mask(request)
        self.selected = selected.filter { Self.allowed($0) }
        self.update = update
    }

    public func start() -> Bool {
        guard AXIsProcessTrusted(), monitor == nil else { return false }
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .scrollWheel, .keyDown]) { [weak self] event in
            MainActor.assumeIsolated { self?.receive(event) }
        }
        guard monitor != nil else { return false }
        activation = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.activated() }
        }
        // For an app that says nothing when it changes.
        idle = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled else { return }
                self?.look()
            }
        }
        activated()
        return true
    }

    /// Only the apps that were picked are listened to.
    private func activated() {
        switchedAt = ProcessInfo.processInfo.systemUptime
        if let front = NSWorkspace.shared.frontmostApplication, selected.contains(front), Self.allowed(front) {
            app.attach(pid: front.processIdentifier)
        } else { app.detach() }
        changed()
    }

    /// Runs for every notification, so it only notes the time.
    private func changed() {
        let now = ProcessInfo.processInfo.systemUptime
        if last != nil, last?.changed == nil { last?.changed = now }
        if changedMeanwhile == nil { changedMeanwhile = now }
        look()
    }

    /// One look for all that asked since the last one, with a rest as long as the look took.
    private func look() {
        lookWanted = true
        guard monitor != nil, looking == nil else { return }
        looking = Task { [weak self] in
            while let self, self.lookWanted, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))   // let the burst go on
                guard !Task.isCancelled else { return }
                self.lookWanted = false
                self.changedMeanwhile = nil
                let start = ProcessInfo.processInfo.systemUptime
                await self.refresh()
                let took = (ProcessInfo.processInfo.systemUptime - start) * 1000
                try? await Task.sleep(for: .milliseconds(Int(max(100, took))))
            }
            guard !Task.isCancelled else { return }
            self?.looking = nil
        }
    }

    /// Something was typed: a second without more ends the edit.
    private func keepTyping() {
        typingPaused = false
        pause?.cancel()
        pause = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self else { return }
            self.typingPaused = true
            self.look()
        }
    }

    public func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if let activation { NSWorkspace.shared.notificationCenter.removeObserver(activation) }
        activation = nil
        app.detach()
        for t in [looking, idle, pause] { t?.cancel() }
        looking = nil; idle = nil; pause = nil
        last = nil
        edit = nil
    }

    private func context() -> Context? {
        guard !IsSecureEventInputEnabled(), AXIsProcessTrusted(),
              let running = NSWorkspace.shared.frontmostApplication, selected.contains(running),
              Self.allowed(running), let id = running.bundleIdentifier,
              let window = AX.focusedWindow(AX.app(running.processIdentifier)),
              let title = AX.string(window, kAXTitleAttribute),
              !Blackout().covers(bundleId: id, title: title), !title.localizedCaseInsensitiveContains("private")
        else { return nil }
        let app = AppIdentity(name: running.localizedName ?? id, bundleId: id, pid: running.processIdentifier)
        if Self.isBrowser(id) {
            let listed = ScreenCapture.titles(pid: app.pid, at: AX.frame(window))
            guard !Blackout().covers(app: app, title: title, listed: listed, english: Browser.isEnglish(id, pid: app.pid)),
                  id.lowercased() != "com.google.chrome" || Self.chromeSigned(title) else { return nil }
        }
        let focus = AX.focusedElement(pid: running.processIdentifier)
        if let focus, Self.secure(focus) { return nil }
        return Context(app: app, window: window, focus: focus, title: title)
    }

    private static func secure(_ element: AXUIElement) -> Bool {
        AX.string(element, kAXRoleAttribute) == nil ||
            AX.string(element, kAXSubroleAttribute) == kAXSecureTextFieldSubrole ||
            AX.bool(element, "AXProtectedContent") == true
    }

    private static func mask(_ text: String) -> String {
        AXWalker.clean(text).replacingOccurrences(
            of: #"(?i)(?:\d[ .-]?){6,}|(?:sk-|ghp_|github_pat_|xox[baprs]-|AKIA)[\w.-]+|[a-z0-9_+/=-]{20,}|\S+@\S+"#,
            with: "[masked]", options: .regularExpression)
    }

    // Editable values never enter the batch, but many editors repeat the first line in sidebars, menu
    // items or window titles. Once typing starts, a label not seen before is masked if it repeats what
    // was typed. Controls keep their names even when some text was missed; other text does not.
    private func label(_ raw: String, isControl: Bool = true) -> String {
        let clean = Self.mask(raw)
        if !typing { originalLabels.insert(clean) }
        if originalLabels.contains(clean) || request.contains(clean) { return clean }
        return typed.isRepeated(in: raw) || (!isControl && (missedText || pending != nil)) ? "[masked]" : clean
    }

    private func settle() {
        guard pending != nil else { return }
        pending = nil
        if edit == nil || editLength < 3 { missedText = true }
        typed.close(more: true)
    }

    /// Notes that text was typed or pasted, not which. The text itself is read from the field.
    private func noteKey(_ event: NSEvent, _ current: Context?) {
        guard let front = NSWorkspace.shared.frontmostApplication, selected.contains(front) else { return }
        if event.modifierFlags.contains(.command) || event.modifierFlags.contains(.control) {
            guard event.modifierFlags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "v" else { return }
        } else if Self.namedKeys.contains(event.keyCode) {
            if [36, 48, 76].contains(event.keyCode) { settle() }
            return
        }
        typing = true
        keepTyping()
        guard let focus = current?.focus else { missedText = true; return }
        if let pending, !CFEqual(pending, focus) { settle() }
        pending = focus
    }
    private static let namedKeys: Set<UInt16> = [36, 53, 48, 76, 123, 124, 125, 126]

    /// - Parameters:
    ///   - pages: where the web pages are, in a browser.
    ///   - focus: the focused control, in a browser.
    private func batch(_ raw: JevCore.Observation, pages: [Frame]?, focus: AXUIElement?) -> DecisionBatch {
        func isInPage(_ f: Frame) -> Bool {
            (pages ?? []).contains { CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height).contains(CGPoint(x: f.x + f.width / 2, y: f.y + f.height / 2)) }
        }
        // The address bar lists pages the person was on before, over the page itself.
        let inAddressBar = pages != nil && focus.flatMap(AX.frame).map { !isInPage($0) } ?? false
        /// Outside the page, a name can be the title of another tab or of a page from the history: a mail's subject, say.
        func maybeOtherPage(_ e: Element) -> Bool {
            guard pages != nil else { return false }
            let inPage = isInPage(e.frame)
            return !Self.controls.contains(e.role) ? !inPage || inAddressBar : !inPage && ["radio", "tab"].contains(e.role)
        }
        var o = raw
        o.app.name = Self.mask(o.app.name)
        o.focusedField?.valuePreview = nil
        o.focusedField?.placeholder = nil
        if let name = raw.focusedField?.label { o.focusedField?.label = label(name) }
        o.offscreen = []
        o.pageHost = nil
        o.texts = []
        func clean(_ elements: [Element]) -> [Element] {
            elements.filter { !$0.secure }.map { el in
                var e = el
                e.text = maybeOtherPage(el) ? "[masked]" : label(el.text, isControl: Self.controls.contains(el.role))
                e.container = el.container.map { label($0) }
                return e
            }
        }
        o.elements = clean(raw.elements)
        o.withheld = clean(raw.withheld)
        // A browser's other menus (History, Bookmarks, Tab, Profiles) name pages and people.
        o.menus = raw.menus.filter { m in pages == nil || ["File ›", "Edit ›", "View ›"].contains { m.path.hasPrefix($0) } }
            .map { MenuItem(id: $0.id, path: label($0.path)) }
        let spans = Spans.extract(from: request)
        let options = StepCandidates.build(from: o, words: request, spans: spans).filter {
            if case .openApp(let id, _) = $0.action {
                return selected.contains { !$0.isTerminated && $0.bundleIdentifier == id }
            }
            return true
        }
        let words = Utterance(id: o.snapshotId, physicalId: o.snapshotId, revision: 1, rawText: request,
                              isFinal: true, startedAt: o.takenAt, updatedAt: o.takenAt)
        return DecisionBatch(snapshotId: o.snapshotId, intentEpoch: 0, utterance: words,
                             customInstructions: "", observation: o, candidates: options, spans: spans)
    }

    private func refresh() async {
        guard let before = context() else { forget(); return }
        // The address is read on both sides of the look, so a page that loads meanwhile is never kept.
        let inBrowser = Self.isBrowser(before.app.bundleId)
        guard !inBrowser || Self.pages(in: before.window) != nil else { forget(); return }
        await perception.invalidate()
        let raw = await perception.observe(app: before.app)
        guard !Task.isCancelled, let now = context() else { forget(); return }
        // The title changed under a look because of what is being typed: look again, and keep the text from before.
        if pending != nil, !before.matches(now), before.sameField(now) { lookWanted = true; return }
        guard before.matches(now), !raw.unavailable, raw.focusedField?.secure != true, !raw.elements.isEmpty else {
            forget(); return
        }
        let pages = inBrowser ? Self.pages(in: now.window) : nil
        guard !inBrowser || pages != nil else { forget(); return }
        if let pending, now.focus.map({ CFEqual(pending, $0) }) != true { settle() }
        let value = raw.focusedField == nil ? nil : now.focus.flatMap { AX.string($0, kAXValueAttribute) }
        guard !IsSecureEventInputEnabled(), monitor != nil else { forget(); return }
        if let old = last, old.context.app.pid != now.app.pid, old.stands(at: switchedAt - 1) {   // the click or keys that switched came a moment before
            append(old, "switch", Self.mask(now.app.name)) {
                if case .openApp(let id, _) = $0.action { return id == now.app.bundleId }
                return false
            }
        }
        if let old = last, old.context.sameField(now), old.context.title == now.title || pending != nil,
           let value, let previous = old.value, value != previous {
            recordEdit(old, value)
        } else if typingPaused { edit = nil; typingPaused = false }
        last = Look(context: now, input: batch(raw, pages: pages, focus: now.focus), completed: ProcessInfo.processInfo.systemUptime, value: value, changed: changedMeanwhile)
    }

    private func forget() {
        settle()
        last = nil
        edit = nil
    }

    // Compare successive accessibility values, never decode ordinary keystrokes.
    private func recordEdit(_ old: Look, _ value: String) {
        typing = true
        if let edit, edit.context.sameField(old.context), steps.last?.kind == "type" {
            steps.removeLast()
        } else { typed.close(); edit = old; editLength = 0 }
        keepTyping()
        guard let edit, let base = edit.value else { return }
        let prefix = zip(base, value).prefix { $0 == $1 }.count
        let tail = value.dropFirst(prefix)
        let suffix = zip(base.dropFirst(prefix).reversed(), tail.reversed()).prefix { $0 == $1 }.count
        let inserted = String(tail.dropLast(suffix))
        if inserted.isEmpty { settle() } else { pending = nil }
        editLength = inserted.count
        // Letters typed inside a word make a new word: compare labels with all of it.
        func inWord(_ c: Character) -> Bool { c.isLetter || c.isNumber }
        let whole = inserted.isEmpty ? "" : String(value.prefix(prefix).reversed().prefix(while: inWord).reversed())
            + inserted + String(value.suffix(suffix).prefix(while: inWord))
        typed.update(whole, inRequest: request.contains(whole))
        let text = !inserted.isEmpty && request.contains(inserted) ? inserted : "typed other text"
        let field = edit.input.observation.focusedField
        append(edit, "type", field?.label ?? field?.role ?? "focused field", text, inserted.count) {
            if case .typeText = $0.action { return $0.targetElementId == nil }
            return false
        }
    }

    private func append(_ look: Look, _ kind: String, _ control: String, _ text: String? = nil,
                        _ length: Int? = nil, match: (Candidate) -> Bool) {
        if kind != "type" { edit = nil }
        steps.append(WorkflowStep(time: Date(), input: look.input, kind: kind, control: control,
                                  candidateID: look.input.candidates.first(where: match)?.id, text: text, length: length))
        update(steps)
    }

    private func receive(_ event: NSEvent) {
        defer { changed() }
        let current = context()
        if event.type == .keyDown { noteKey(event, current) }
        guard let last, event.timestamp >= last.completed, last.stands(at: event.timestamp),
              let current, last.context.matches(current), let cg = event.cgEvent else { return }
        let o = last.input.observation
        if event.type == .keyDown {
            let pid = cg.getIntegerValueField(.eventTargetUnixProcessID)
            guard pid == 0 || pid == current.app.pid else { return }
            let flags = event.modifierFlags.intersection([.control, .command, .option, .shift])
            let key = event.keyCode
            guard flags.contains(.command) || flags.contains(.control) || Self.namedKeys.contains(key) else {
                return
            }
            let name = [36:"Return", 53:"Escape", 48:"Tab", 76:"Enter"][Int(key)] ?? "key \(key)"
            let mods = (flags.contains(.command) ? "⌘" : "") + (flags.contains(.control) ? "⌃" : "")
                + (flags.contains(.option) ? "⌥" : "") + (flags.contains(.shift) ? "⇧" : "")
            let modifiers = cg.flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift])
            let menu = last.input.candidates.first { option in
                guard case .menuItem(_, let path) = option.action,
                      let item = MenuBar.item(pid: current.app.pid, path: path.components(separatedBy: " › ")),
                      let shortcut = AX.menuShortcut(item) else { return false }
                return shortcut.keyCode == key && shortcut.flags == modifiers
            }
            guard !IsSecureEventInputEnabled() else { return }
            if let menu, case .menuItem(_, let path) = menu.action {
                append(last, "shortcut", path) { $0.id == menu.id }
            } else {
                append(last, "shortcut", mods + name) {
                    flags.isEmpty && (([36, 76].contains(key) && $0.action == .pressEnter) || (key == 53 && $0.action == .pressEscape))
                }
            }
            return
        }
        let p = cg.location
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p.x), Float(p.y), &hit) == .success,
              let hit, !Self.secure(hit), let window = AX.element(hit, kAXWindowAttribute),
              CFEqual(window, current.window), !IsSecureEventInputEnabled() else { return }
        if event.type == .scrollWheel {
            let direction: ScrollDirection = event.scrollingDeltaY < 0 ? .down : .up
            let elapsed = Date().timeIntervalSince(scrolling)
            scrolling = Date()
            guard event.scrollingDeltaY != 0, elapsed > 0.25 || steps.last?.control != direction.rawValue else { return }
            append(last, "scroll", direction.rawValue) {
                if case .scroll(let d, _) = $0.action { return direction == d }
                return false
            }
            return
        }
        let target = (o.elements + o.withheld).filter {
            let f = $0.frame
            return CGRect(x: f.x, y: f.y, width: f.width, height: f.height).contains(p)
        }.min { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
        let control = target.map { "\($0.id) \($0.text)" } ?? "unlisted at \(Int(p.x)), \(Int(p.y))"
        append(last, event.type == .leftMouseDown ? "click" : "right click", control) {
            event.type == .leftMouseDown && target != nil && $0.targetElementId == target?.id && $0.action.kind == "click_element"
        }
    }
}
