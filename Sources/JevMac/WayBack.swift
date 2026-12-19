import AppKit
import JevCore
import Synchronization

/// Owned by one panel session. Only the synchronous input tap writes this counter.
public final class ManualInput: Sendable {
    private let generation = Mutex(0)
    var value: Int { generation.withLock { $0 } }
    public func observe(_ event: InputObservation) {
        guard !event.isOurs, event.targetPid != ProcessInfo.processInfo.processIdentifier,
              [.keyDown, .mouseDown, .scroll].contains(event.kind) else { return }
        generation.withLock { $0 &+= 1 }
    }
}

public actor WayBack: ActionHistory {
    public nonisolated let manual = ManualInput()
    struct Context {
        let app: AppIdentity
        let window: AXUIElement?
        let field: AXUIElement?
        let value: Int?
        let title: Int?
        let generation: Int
        let frame: Frame?
        let full: Bool?
        let windows: [AXUIElement]
        let page: Int?
        let tab: AXUIElement?
        let tabCount: Int
        let scroll: (bar: AXUIElement, value: Double)?
        let finderUndo: Int?
        let safe: Bool

        init(_ generation: Int, scrolling: Bool = false) {
            self.generation = generation
            let front = Apps.frontmost(), pid = front.pid
            app = front
            let win = pid > 0 ? AX.focusedWindow(AX.app(pid)) : nil
            window = win
            let name = win.flatMap { AX.string($0, kAXTitleAttribute) }
            title = name?.hashValue
            let allowed = pid > 0 && !Config.denyApps.contains(front.bundleId)
                && !Blackout().covers(bundleId: front.bundleId, title: name)
                && AX.focusedField(pid: pid)?.secure != true
            safe = allowed
            let focused = allowed ? AX.focusedElement(pid: pid) : nil
            field = focused
            value = focused.flatMap { AX.string($0, kAXValueAttribute)?.hashValue }
            frame = win.flatMap(AX.frame)
            full = win.flatMap { AX.bool($0, "AXFullScreen") }
            windows = allowed ? AX.attr(AX.app(pid), kAXWindowsAttribute) as? [AXUIElement] ?? [] : []
            let browser = allowed && Browser.isBrowser(front.bundleId)
            page = browser ? Browser.documentURL(pid: pid)?.hashValue : nil
            let tabs = browser ? BrowserEditTask.tabButtons(pid: pid) : []
            tabCount = tabs.count
            tab = tabs.first { AX.bool($0, kAXValueAttribute) == true || AX.bool($0, kAXSelectedAttribute) == true }
            if allowed, scrolling, let win, let frame {
                scroll = AX.scrollBar(window: win, at: CGPoint(x: frame.center.x, y: frame.y + frame.height * 0.45))
            } else { scroll = nil }
            finderUndo = allowed && front.bundleId == "com.apple.finder" ? Self.finderCommand(pid, "Undo")?.hashValue : nil
        }

        static func finderCommand(_ pid: pid_t, _ verb: String) -> String? {
            guard let item = MenuBar.item(pid: pid, path: ["Edit", verb]), AX.bool(item, kAXEnabledAttribute) == true,
                  let title = AX.string(item, kAXTitleAttribute),
                  ["Move", "Rename", "Trash"].contains(where: { title.hasPrefix(verb + " " + $0) }) else { return nil }
            return title
        }

        func matches(_ current: Context) -> Bool {
            safe && current.safe && generation == current.generation && app.isSame(as: current.app)
                && window == current.window && title == current.title && tab == current.tab
                && tabCount == current.tabCount && page == current.page && field == current.field
        }
    }

    enum Reverse {
        case edit, finder, activate, quit, selectTab, closeTab, reopen, back, forward
        case scroll, frame, minimize, full, closeWindow, dismiss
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
    private var pending: Context?
    var active: UUID?
    private var irreversible: String?
    private var link = false
    private var launched = false
    private var scrolling = false

    public func prepare(_ action: Action, on screen: Observation) {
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
        pending = screen.unavailable || screen.blackedOut || screen.focusedField?.secure == true
            ? nil : Context(manual.value, scrolling: scrolling)
    }

    public func finish(_ action: Action, result: ExecutionOutcome, change: SettingChange) {
        defer { pending = nil }
        guard result.result.status == .acknowledged else { return }
        future.removeAll()
        guard let before = pending, let active else { return }
        let after = Context(manual.value, scrolling: scrolling)
        let reverse = irreversible == nil ? inverse(action, result.result.detail, before, after, change) : .unavailable
        past.append(Entry(request: active, label: irreversible ?? Self.label(action), before: before, after: after, reverse: reverse))
        if past.count > 50 { past.removeFirst() }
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
        if b.finderUndo != nil, b.finderUndo != a.finderUndo { return .finder }
        if a.window != b.window, b.window != nil {
            switch action {
            case .systemWorkflow(.window), .systemWorkflow(.restore): return .activate
            case .openFile, .openFolder, .menuItem, .clickElement:
                if let win = b.window, !a.windows.contains(win), b.windows.count == a.windows.count + 1 { return .closeWindow }
            default: break
            }
        }
        if Browser.isBrowser(b.app.bundleId) {
            if b.tabCount == a.tabCount + 1, b.tab != nil, b.tab != a.tab { return .closeTab }
            if b.tabCount > 0, b.tabCount + 1 == a.tabCount { return .reopen }
            switch action {
            case .systemWorkflow(.close): return .reopen
            case .workflow(.cycle), .workflow(.number), .workflow(.title):
                if a.tab != nil, b.tab != nil, a.tab != b.tab { return .selectTab }
            case .goBack, .workflow(.back): return .forward
            case .workflow(.visit), .workflow(.link), .workflow(.forward): return .back
            default:
                if link || Undo.inverse(of: action, detail: detail) == .goBack { return .back }
            }
        }
        guard a.window == b.window, b.window != nil else { return .unavailable }
        switch action {
        case .systemWorkflow(.tile), .systemWorkflow(.center): return .frame
        case .systemWorkflow(.full), .systemWorkflow(.exit): return .full
        case .workflow(.type), .workflow(.fill), .workflow(.dictate), .workflow(.paste),
             .systemWorkflow(.plain), .systemWorkflow(.cut), .typeText:
            if b.field != nil, b.value != nil, a.field != b.field || a.value != b.value { return .edit }
        default: break
        }
        if scrolling, let old = a.scroll, let now = b.scroll, old.bar == now.bar, old.value != now.value { return .scroll }
        return .unavailable
    }
}
