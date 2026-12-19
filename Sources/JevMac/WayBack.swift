import AppKit
import JevCore
import Synchronization

/// Owned by one panel session. Detect input during an action and whenever monitoring stops.
public final class ManualInput: Sendable {
    private let generation = Mutex(0)
    var value: Int { generation.withLock { $0 } }
    public func observe(_ event: InputObservation) {
        guard !event.isOurs, event.targetPid != ProcessInfo.processInfo.processIdentifier,
              [.keyDown, .mouseDown, .scroll].contains(event.kind) else { return }
        invalidate()
    }
    public func invalidate() { generation.withLock { $0 &+= 1 } }
}

public actor WayBack: ActionHistory {
    public nonisolated let manual = ManualInput()
    struct Context {
        let app: AppIdentity
        let window: AXUIElement?
        let field: AXUIElement?
        let value: Int?
        let editable: Bool
        let title: Int?
        let generation: Int
        let frame: Frame?
        let full: Bool?
        let windows: [AXUIElement]
        let transient: AXUIElement?
        let page: Int?
        let document: URL?
        let tab: AXUIElement?
        let tabCount: Int
        let scroll: (bar: AXUIElement, value: Double)?
        let finderUndo: Int?
        let safe: Bool

        init(_ generation: Int, scrolling: Bool = false, closing: Bool = false) {
            self.generation = generation
            let front = Apps.frontmost(), pid = front.pid
            app = front
            let win = pid > 0 ? AX.focusedWindow(AX.app(pid)) : nil
            window = win
            let name = win.flatMap { AX.string($0, kAXTitleAttribute) }
            title = name?.hashValue
            let visible = pid > 0 && !Config.denyApps.contains(front.bundleId)
                && !Blackout().covers(bundleId: front.bundleId, title: name)
            let editor = visible ? AX.focusedField(pid: pid) : nil
            let allowed = visible && editor?.secure != true
            editable = allowed && editor != nil
            safe = allowed
            let focused = allowed ? AX.focusedElement(pid: pid) : nil
            field = focused
            value = editable ? focused.flatMap { AX.string($0, kAXValueAttribute)?.hashValue } : nil
            frame = win.flatMap(AX.frame)
            full = win.flatMap { AX.bool($0, "AXFullScreen") }
            windows = allowed ? AX.attr(AX.app(pid), kAXWindowsAttribute) as? [AXUIElement] ?? [] : []
            transient = allowed ? Self.transient(win, focused) : nil
            let browser = allowed && Browser.isBrowser(front.bundleId)
            // Avoid a full web tree walk on the critical path. Never retain a browser URL.
            let address = allowed ? win.flatMap { AX.string($0, kAXDocumentAttribute) } : nil
            page = browser ? address?.hashValue : nil
            if closing, !browser, let address, let url = URL(string: address), url.isFileURL,
               !["app", "command", "workflow", "scpt"].contains(url.pathExtension.lowercased()) {
                document = url
            } else { document = nil }
            let tabs = browser ? BrowserEditTask.tabButtons(pid: pid) : []
            tabCount = tabs.count
            tab = tabs.first { AX.bool($0, kAXValueAttribute) == true || AX.bool($0, kAXSelectedAttribute) == true }
            if allowed, scrolling, let win, let frame {
                scroll = AX.scrollBar(window: win, at: CGPoint(x: frame.center.x, y: frame.y + frame.height * 0.45))
            } else { scroll = nil }
            finderUndo = allowed && front.bundleId == "com.apple.finder" ? Self.finderCommand(pid, "Undo")?.hashValue : nil
        }

        static func transient(_ window: AXUIElement?, _ focus: AXUIElement?) -> AXUIElement? {
            if let focus, let role = AX.string(focus, kAXRoleAttribute), [kAXMenuRole, kAXMenuItemRole].contains(role) {
                return role == kAXMenuRole ? focus : AX.element(focus, kAXParentAttribute)
            }
            guard let window else { return nil }
            if AX.string(window, kAXRoleAttribute) == kAXSheetRole { return window }
            return AX.children(window).first { AX.string($0, kAXRoleAttribute) == kAXSheetRole }
        }

        static func finderCommand(_ pid: pid_t, _ verb: String) -> String? {
            guard let item = MenuBar.item(pid: pid, path: ["Edit", verb]), AX.bool(item, kAXEnabledAttribute) == true,
                  let title = AX.string(item, kAXTitleAttribute),
                  ["Move", "Rename", "Trash"].contains(where: { title.hasPrefix(verb + " " + $0) }) else { return nil }
            return title
        }

        func matches(_ current: Context, for reverse: Reverse) -> Bool {
            guard safe, current.safe else { return false }
            switch reverse {
            case .setting, .minimize, .file: return true // checked directly against the saved target
            default: break
            }
            guard app.isSame(as: current.app), window == current.window,
                  transient == current.transient else { return false }
            switch reverse {
            case .frame, .full, .activate: return true
            default: break
            }
            guard tab == current.tab, page == current.page else { return false }
            if Browser.isBrowser(app.bundleId), page == nil, title != current.title { return false }
            switch reverse {
            case .edit: return field != nil && field == current.field && WayBack.sameText(value, current.value)
            case .quit, .closeWindow, .closeTab:
                return title == current.title && tabCount == current.tabCount && field == current.field
            case .reopen: return tabCount == current.tabCount
            default: return true
            }
        }
    }

    static func sameText(_ expected: Int?, _ actual: Int?) -> Bool {
        expected != nil && expected == actual
    }

    enum Motion: Equatable {
        case lines(Int), page(up: Bool), edge

        init?(_ action: Action) {
            switch action {
            case .scroll(let direction, let amount):
                guard amount != .end else { self = .edge; return }
                let lines = amount == .little ? 6 : 18
                self = .lines(direction == .up ? -lines : lines)
            case .workflow(.scroll(let direction)): self = .page(up: direction == .up)
            case .workflow(.edge): self = .edge
            default: return nil
            }
        }

        var opposite: Self {
            switch self {
            case .lines(let n): .lines(-n)
            case .page(let up): .page(up: !up)
            case .edge: .edge
            }
        }
    }
    var approximate = false

    enum Reverse {
        case edit, file(FinderMove), finder, activate, quit, selectTab, closeTab, reopen, back, forward
        case scroll(Motion), frame, minimize, full, closeWindow, reopenWindow, dismiss
        case setting(SystemWorkflow, SystemWorkflow)
        case unavailable
    }

    struct Entry {
        let request: UUID
        let label: String
        let before: Context
        let after: Context
        let reverse: Reverse
    }
    var past: [Entry] = []
    var future: [Entry] = []
    private var file: FinderMove?
    private var pending: Context?
    private var active: UUID?
    private var irreversible: String?
    private var link = false
    private var launched = false
    private var scrolling = false

    private var settling: Task<Void, Never>?

    func waitForSettlement() async {
        await settling?.value
    }

    public func prepare(_ action: Action, on screen: Observation) {
        settling?.cancel()
        settling = nil
        active = HistoryScope.request
        switch action {
        case .scroll, .workflow(.scroll), .workflow(.edge): scrolling = true
        default: scrolling = false
        }
        irreversible = nil
        link = false
        var button = ""
        switch action {
        case .pim(.send): irreversible = "a sent email"
        case .pim(.compose(let plan)) where plan.send || plan.id == "gmail.send":
            irreversible = plan.mail ? "a sent email" : "a sent message"
        case .clickElement(let id):
            if let element = screen.elements.first(where: { $0.id == id }) {
                link = element.role == "link"
                if !link { button = element.text }
            }
        case .workflow(.button(let name)): button = name
        case .menuItem(_, let path): button = path
        default: break
        }
        for hit in LockedListGate.labelCategories(button) {
            switch hit.category {
            case .pay: irreversible = "a payment"
            case .send: irreversible = "a sent message"
            case .post: irreversible = "a published post"
            default: break
            }
        }
        launched = false
        if case .openApp(let id, _) = action { launched = !id.isEmpty && Apps.running(bundleId: id) == nil }
        let closing: Bool
        switch action {
        case .systemWorkflow(.close): closing = true
        case .menuItem(_, let path): closing = path.lowercased().hasSuffix("close window")
        default: closing = false
        }
        pending = screen.unavailable || screen.blackedOut || screen.focusedField?.secure == true
            ? nil : Context(manual.value, scrolling: scrolling, closing: closing)
        if let pending, pending.safe, pending.app.bundleId == "com.apple.finder", let win = pending.window {
            file = FinderMove.selected(in: win)
        } else { file = nil }
    }

    // R1 dispatches "not checked" as acknowledged with unknown verification.
    static func records(_ status: DispatchStatus) -> Bool { status != .failed }

    public func finish(_ action: Action, result: ExecutionOutcome, change: SettingChange) {
        defer { pending = nil; file = nil }
        guard Self.records(result.result.status) else { return }
        future.removeAll()
        let after = Context(manual.value, scrolling: scrolling)
        // A missing snapshot blocks reversal of this and earlier steps.
        var reverse = Reverse.unavailable
        if let before = pending, irreversible == nil {
            reverse = inverse(action, result.result.detail, before, after, change)
        }
        past.append(Entry(request: active ?? UUID(), label: irreversible ?? Self.label(action),
                          before: pending ?? after, after: after, reverse: reverse))
        if past.count > 50 { past.removeFirst() }

        // A launch can return before its first window. Navigation can return before the title.
        // Keep the immediate snapshot until two observations agree. Never delay the next step.
        switch action {
        case .openApp, .openSite, .webSearch, .goBack, .workflow(.newTab), .workflow(.visit),
             .workflow(.link), .workflow(.back), .workflow(.forward): break
        default: return
        }
        guard let before = pending, before.generation == after.generation, after.safe,
              irreversible == nil else { return }
        switch reverse {
        case .quit, .activate, .back, .forward, .closeTab, .closeWindow: break
        default: return
        }
        settling = Task {
            var samples = Settlement()
            for delay in [300, 150, 150, 150] {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                guard !Task.isCancelled, manual.value == after.generation else { return }
                let current = Context(manual.value)
                guard current.safe, Self.canRefresh(after.app, current.app, initial: after.generation,
                                                   latest: manual.value),
                      after.window == nil || after.window == current.window,
                      after.tab == nil || after.tab == current.tab else { return }
                if samples.observe(window: current.window, title: current.title, page: current.page,
                                   tab: current.tab, count: current.tabCount, field: current.field),
                   let last = past.last {
                    past[past.count - 1] = Entry(request: last.request, label: last.label, before: before,
                                                 after: current, reverse: reverse)
                    return
                }
            }
        }
    }

    struct Settlement {
        private var previous: (AXUIElement?, Int?, Int?, AXUIElement?, Int, AXUIElement?)?

        mutating func observe(window: AXUIElement?, title: Int?, page: Int?, tab: AXUIElement?,
                              count: Int, field: AXUIElement?) -> Bool {
            let sample = (window, title, page, tab, count, field)
            defer { previous = sample }
            guard let previous, window != nil else { return false }
            return sample == previous
        }
    }

    static func canRefresh(_ original: AppIdentity, _ current: AppIdentity, initial: Int, latest: Int) -> Bool {
        initial == latest && original.isSame(as: current)
    }

    private static func label(_ action: Action) -> String {
        switch action {
        case .typeText: "typing"
        case .workflow(.newTab): "opening a tab"
        case .workflow(.close): "closing a tab"
        case .workflow(.cycle), .workflow(.title), .workflow(.number): "switching tabs"
        case .workflow(.visit), .openSite, .webSearch: "opening a page"
        case .openApp: "opening an app"
        case .clickElement: "a click"
        case .scroll, .workflow(.scroll), .workflow(.edge): "scrolling"
        case .menuItem: "a menu command"
        case .systemWorkflow(.volume), .systemWorkflow(.adjust): "changing volume"
        default: action.kind.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: ".", with: " ")
        }
    }

    static func closedWindow(before: Int, after: Int, disappeared: Bool) -> Bool {
        disappeared && before == after + 1
    }

    private func inverse(_ action: Action, _ detail: String, _ a: Context, _ b: Context, _ change: SettingChange) -> Reverse {
        guard a.safe, b.safe, a.generation == b.generation else { return .unavailable }
        if let (old, new) = change.values { return .setting(old, new) }
        switch action {
        case .openApp(let id, _) where id == b.app.bundleId && a.app.pid != b.app.pid:
            return launched && detail == "launched" ? .quit : .activate
        case .systemWorkflow(.previousApp), .systemWorkflow(.hide): return .activate
        case .systemWorkflow(.minimize): return .minimize
        default: break
        }
        guard a.app.isSame(as: b.app) else { return .unavailable }
        if Self.closedWindow(before: a.windows.count, after: b.windows.count,
                             disappeared: a.window.map { a.windows.contains($0) && !b.windows.contains($0) } == true) {
            if Browser.isBrowser(a.app.bundleId) { return .reopen }
            return .reopenWindow
        }
        if b.transient != nil, a.transient != b.transient { return .dismiss }
        if let file, file.record() { return .file(file) }
        if b.finderUndo != nil, b.finderUndo != a.finderUndo { return .finder }
        if a.window != b.window, b.window != nil {
            switch action {
            case .systemWorkflow(.window), .systemWorkflow(.restore): return .activate
            case .openFile, .openFolder, .menuItem, .clickElement, .newNote, .openSite, .webSearch:
                if let win = b.window, !a.windows.contains(win), b.windows.count == a.windows.count + 1 { return .closeWindow }
            default: break
            }
        }
        if Browser.isBrowser(b.app.bundleId), a.window == b.window {
            if a.tabCount > 0, b.tabCount == a.tabCount + 1, b.tab != nil, b.tab != a.tab { return .closeTab }
            if b.tabCount > 0, b.tabCount + 1 == a.tabCount { return .reopen }
            switch action {
            case .workflow(.cycle), .workflow(.number), .workflow(.title):
                if a.tab != nil, b.tab != nil, a.tab != b.tab { return .selectTab }
            case .goBack, .workflow(.back): return .forward
            case .workflow(.visit), .workflow(.link), .workflow(.forward): return .back
            default:
                if (link && (a.page != b.page || a.title != b.title)) || Undo.inverse(of: action, detail: detail) == .goBack { return .back }
            }
        }
        guard a.window == b.window, b.window != nil else { return .unavailable }
        switch action {
        case .systemWorkflow(.tile), .systemWorkflow(.center): return .frame
        case .systemWorkflow(.full), .systemWorkflow(.exit): return .full
        case .typeText, .newNote:
            if case .menuItem = Undo.inverse(of: action, detail: detail), b.field != nil,
               b.value != nil, a.field == b.field, a.value != b.value { return .edit }
        case .workflow(.type), .workflow(.fill), .workflow(.dictate), .workflow(.paste),
             .systemWorkflow(.plain), .systemWorkflow(.cut):
            if b.field != nil, b.value != nil, a.field != b.field || a.value != b.value { return .edit }
        default: break
        }
        if let motion = Motion(action), a.tab == b.tab, a.page == b.page {
            if let old = a.scroll, let now = b.scroll {
                guard old.bar == now.bar, old.value != now.value else { return .unavailable }
            } else if motion == .edge {
                return .unavailable
            }
            return .scroll(motion)
        }
        return .unavailable
    }
}
