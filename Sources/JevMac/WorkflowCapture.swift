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

/// A separate, watch-only process owns this object. No screen reader, run log or action runner.
@MainActor
public final class WorkflowCapture {
    private static let blocked = Set((Array(Config.denyApps) + Array(Config.browserBundleIds)
        + Array(Blackout.defaultApps)).map { $0.lowercased() })
        .union(LockedListGate.messagingApps).union(LockedListGate.shellApps)
        .union(LockedListGate.systemApps).union(LockedListGate.browserApps)
        .union(LockedListGate.editorsWithTerminal)

    public static func allowed(_ app: NSRunningApplication) -> Bool {
        guard let id = app.bundleIdentifier?.lowercased(), !id.isEmpty else { return false }
        return app.activationPolicy == .regular && app.processIdentifier != getpid()
            && !blocked.contains(id) && !id.hasPrefix("com.jetbrains.")
    }

    private struct Context {
        let app: AppIdentity
        let window: AXUIElement
        let focus: AXUIElement?
        let title: String
        func matches(_ other: Self) -> Bool {
            app.isSame(as: other.app) && CFEqual(window, other.window) && title == other.title
        }
    }
    private struct Look {
        let context: Context
        let input: DecisionBatch
        let completed: TimeInterval
        let value: String?
    }
    private let perception = MacPerception()
    private let selected: [NSRunningApplication]
    private let request: String
    private let update: ([WorkflowStep]) -> Void
    private var steps: [WorkflowStep] = []
    private var monitor: Any?
    private var task: Task<Void, Never>?
    private var last: Look?
    private var edit: Look?
    private var editedAt = Date.distantPast
    private var scrolling = Date.distantPast
    private var originalLabels = Set<String>()
    private var hideNewLabels = false

    public init(request: String, selected: [NSRunningApplication], update: @escaping ([WorkflowStep]) -> Void) {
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
        task = Task {
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        return true
    }

    public func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        task?.cancel()
        task = nil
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
        let focus = AX.focusedElement(pid: running.processIdentifier)
        if let focus, Self.secure(focus) { return nil }
        let app = AppIdentity(name: running.localizedName ?? id, bundleId: id, pid: running.processIdentifier)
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

    // Editable values never enter the batch. Once an edit starts, suppress fresh labels too:
    // many editors mirror the first line in sidebars, menu items or window titles.
    private func label(_ raw: String) -> String {
        let clean = Self.mask(raw)
        if !hideNewLabels { originalLabels.insert(clean) }
        return originalLabels.contains(clean) || request.contains(clean) ? clean : "[masked]"
    }

    private func batch(_ raw: JevCore.Observation) -> DecisionBatch {
        var o = raw
        o.app.name = Self.mask(o.app.name)
        o.focusedField?.valuePreview = nil
        o.focusedField?.placeholder = nil
        if let name = raw.focusedField?.label { o.focusedField?.label = label(name) }
        o.offscreen = []
        o.pageHost = nil
        func clean(_ elements: [Element]) -> [Element] {
            elements.filter { !$0.secure }.map { el in
                var e = el
                e.text = label(el.text)
                e.container = el.container.map(label)
                return e
            }
        }
        o.elements = clean(raw.elements)
        o.withheld = clean(raw.withheld)
        o.menus = raw.menus.map { MenuItem(id: $0.id, path: label($0.path)) }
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
        guard let before = context() else { last = nil; edit = nil; return }
        await perception.invalidate()
        let raw = await perception.observe(app: before.app)
        guard !Task.isCancelled, let now = context(), before.matches(now),
              !raw.unavailable, raw.focusedField?.secure != true, !raw.elements.isEmpty else {
            last = nil; edit = nil; return
        }
        let value = raw.focusedField == nil ? nil : now.focus.flatMap { AX.string($0, kAXValueAttribute) }
        guard !IsSecureEventInputEnabled(), monitor != nil else { last = nil; edit = nil; return }
        if let old = last, old.context.app.pid != now.app.pid, ProcessInfo.processInfo.systemUptime - old.completed < 1 {
            append(old, "switch", Self.mask(now.app.name)) {
                if case .openApp(let id, _) = $0.action { return id == now.app.bundleId }
                return false
            }
        }
        if let old = last, old.context.matches(now), let a = old.context.focus, let b = now.focus,
           CFEqual(a, b), let value, let previous = old.value, value != previous {
            recordEdit(old, value)
        } else if Date().timeIntervalSince(editedAt) > 1 { edit = nil }
        last = Look(context: now, input: batch(raw), completed: ProcessInfo.processInfo.systemUptime, value: value)
    }

    // Compare successive accessibility values, never decode ordinary keystrokes.
    private func recordEdit(_ old: Look, _ value: String) {
        hideNewLabels = true
        if let edit, edit.context.matches(old.context), let a = edit.context.focus, let b = old.context.focus,
           CFEqual(a, b), steps.last?.kind == "type" {
            steps.removeLast()
        } else { edit = old }
        editedAt = Date()
        guard let edit, let base = edit.value else { return }
        let prefix = zip(base, value).prefix { $0 == $1 }.count
        let tail = value.dropFirst(prefix)
        let suffix = zip(base.dropFirst(prefix).reversed(), tail.reversed()).prefix { $0 == $1 }.count
        let inserted = String(tail.dropLast(suffix))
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
        guard let last, event.timestamp >= last.completed, event.timestamp - last.completed < 1,
              let current = context(), last.context.matches(current), let cg = event.cgEvent else { return }
        let o = last.input.observation
        if event.type == .keyDown {
            let pid = cg.getIntegerValueField(.eventTargetUnixProcessID)
            guard pid == 0 || pid == current.app.pid else { return }
            hideNewLabels = true
            let flags = event.modifierFlags.intersection([.control, .command, .option, .shift])
            let key = event.keyCode
            guard flags.contains(.command) || flags.contains(.control) || [36, 53, 48, 76, 123, 124, 125, 126].contains(key) else {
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
