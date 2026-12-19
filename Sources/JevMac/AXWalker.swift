import AppKit
import ApplicationServices
import Foundation
import JevCore

/// The accessibility walk (plan section 5). One IPC per node through
/// `AXUIElementCopyMultipleAttributeValues`; bounded by `Config.walkNodeCap` and
/// `Config.walkTimeCapSeconds`; returns visible actionable elements in reading order, labelled
/// off-screen pressables, and the live references the executor needs to act on them.
public enum AXWalker {
    public typealias Result = Walk<AXUIElement>

    /// `Ref` is what the source uses to name a node: a live `AXUIElement`, or an index into a
    /// recorded tree.
    public struct Walk<Ref>: @unchecked Sendable {
        public var elements: [Element] = []
        public var offscreen: [Element] = []
        public var refs: [String: Ref] = [:]
        /// Controls left out because their label is on the deny list ("Send", "Delete"). Kept apart
        /// so that text recognition does not offer them again under another name.
        public var withheld: [Element] = []
        /// Every editable, secure or withheld control on screen, whatever its size and whether or not it
        /// made the element cap. Recognised text there is never used.
        public var shields: [Frame] = []
        /// The walk ran out of nodes or time, so there may be fields it never saw.
        public var cutShort = false
        public var cutReason: String?
        public var firstPageControlMs: Double?
        var pageRoot: Ref?
        var targetMs: Double?
        var continuedAfter: String?
        public var hasSecureField = false
        /// Controls without a name that `elements` left out as lookalikes. Only text read from the screen can tell
        /// them apart. Their references are in `refs`.
        public var unnamed: [Element] = []
        /// Visible static text, word for word as the app reports it.
        public var texts: [TextLine] = []
        public var truncated = false
        public var nodes = 0
        public var collapsed = 0
        public var tookMs: Double = 0
        public var windowFrame: Frame?
    }

    // No AXValue here: a note body's value is the whole document, and only static text needs it
    // (read separately during label adoption). Visible children are asked for big lists only.
    static let attributes: [String] = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
                                       kAXEnabledAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute, kAXPlaceholderValueAttribute]
    static let listRoles: Set<String> = [kAXTableRole, kAXOutlineRole, kAXListRole, kAXBrowserRole]
    static let pressActions: Set<String> = [kAXPressAction, kAXConfirmAction, kAXShowMenuAction, kAXIncrementAction, kAXDecrementAction]
    static let containerRoles: Set<String> = [kAXGroupRole, kAXScrollAreaRole, kAXSplitGroupRole, kAXToolbarRole, kAXWindowRole, kAXSheetRole,
                                              kAXDrawerRole, kAXLayoutAreaRole, kAXLayoutItemRole, "AXWebArea", kAXTabGroupRole, kAXListRole,
                                              kAXTableRole, kAXOutlineRole, kAXBrowserRole, kAXColumnRole, kAXScrollBarRole, kAXSplitterRole,
                                              kAXGrowAreaRole, kAXUnknownRole, kAXApplicationRole, "AXSection", "AXHeading"]
    static let textRoles: Set<String> = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole]
    static let alwaysPressable: Set<String> = [kAXButtonRole, kAXMenuButtonRole, kAXPopUpButtonRole, "AXLink", kAXCheckBoxRole, kAXRadioButtonRole,
                                               kAXMenuItemRole, kAXDisclosureTriangleRole, kAXIncrementorRole, kAXSliderRole, "AXTab", kAXMenuBarItemRole]

    private struct Found<Ref> { var element: Element; var ref: Ref; var key: String; var priority: Int }

    public static func walk(pid: pid_t, screen: Frame? = nil) -> Result {
        AX.focusedWindow(AX.app(pid)).map { walk(pid: pid, window: $0, screen: screen) } ?? Result()
    }

    public static func walk(pid: pid_t, window root: AXUIElement, screen: Frame? = nil, cachedPage: AXUIElement? = nil) -> Result {
        let isBrowser = Browser.isBrowser(NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "")
        let frame = AX.frame(root), display = screen ?? displayFrame()
        let start = Mono.now()
        var path: [AXUIElement] = []
        if isBrowser, !PageHint(PageRead.request).tabs {
            if let cachedPage, AX.string(cachedPage, kAXRoleAttribute) == "AXWebArea" {
                path = focusedPath(cachedPage, window: root, until: start + 0.015)
            }
            if path.isEmpty, let focus = AX.focusedElement(pid: pid) {
                path = focusedPath(focus, window: root, until: start + 0.015)
            }
        }
        return walk(LiveAXTree(), root: root, windowFrame: frame, display: display, isBrowser: isBrowser,
                    start: start, preferred: { child, depth in depth < path.count && path[depth] == child })
    }

    // A hint only. Follow the chain down through current, visible children so a stale
    // focus cannot jump windows or bypass a hidden subtree or an editable field.
    private static func focusedPath(_ initial: AXUIElement, window: AXUIElement, until deadline: Double) -> [AXUIElement] {
        var item = initial
        var path: [AXUIElement] = []
        for _ in 0..<40 {
            if item == window { return path.reversed() }
            guard Mono.now() < deadline, let parent = AX.element(item, kAXParentAttribute) else { break }
            path.append(item)
            item = parent
        }
        return []
    }

    private struct Visit<Ref> {
        let ref: Ref
        var depth = 0
        var parent = ""
        var container: String?
        var web = false
        var dialog = false
    }

    /// The walk itself, over any source: the live tree, or a recorded one in tests.
    public static func walk<S: AXTreeSource>(_ source: S, root: S.Ref, windowFrame: Frame?, display: Frame, isBrowser: Bool) -> Walk<S.Ref> {
        walk(source, root: root, windowFrame: windowFrame, display: display, isBrowser: isBrowser,
             start: Mono.now(), preferred: { _, _ in false })
    }

    static func walk<S: AXTreeSource>(_ source: S, root: S.Ref, windowFrame: Frame?, display: Frame,
                                      isBrowser isBrowserWindow: Bool, start t0: Double,
                                      preferred: (S.Ref, Int) -> Bool) -> Walk<S.Ref> {
        var result = Walk<S.Ref>()
        result.windowFrame = windowFrame
        let visible = windowFrame.map { intersect($0, display) } ?? display
        var isRowVisible: (Frame) -> Bool = { f in overlaps(f, visible) }
        if visible.width < 1 || visible.height < 1 { isRowVisible = { _ in true } }

        var found: [Found<S.Ref>] = []
        var offscreen: [Found<S.Ref>] = []
        // Inspect window children before diving into a page so an attached sheet
        // takes precedence. Walk page branches in document order so a wide row
        // of sibling groups cannot hide the buttons inside the first group.
        var queue = [Visit(ref: root)], page: [Visit<S.Ref>] = [], dialogs: [Visit<S.Ref>] = []
        var toolbar: [Visit<S.Ref>] = []
        var head = 0, dialogHead = 0, toolbarHead = 0
        let hint = isBrowserWindow ? PageHint(PageRead.request) : PageHint(nil, label: nil)
        var deadline = t0 + Config.walkTimeCapSeconds
        var nodeCap = Config.walkNodeCap

        while head < queue.count || !page.isEmpty || dialogHead < dialogs.count || toolbarHead < toolbar.count {
            let now = Mono.now()
            if result.nodes >= nodeCap || now >= deadline || Task.isCancelled ||
                (result.continuedAfter != nil && result.targetMs != nil) {
                let reason = Task.isCancelled ? "cancelled" : result.nodes >= nodeCap ? "nodes" : now >= deadline ? "time" : "target"
                if !Task.isCancelled, result.continuedAfter == nil, hint.target != nil, result.targetMs == nil {
                    // Continue the same queues. Never reread the prefix or restart the clock.
                    result.continuedAfter = reason
                    deadline = min(now, deadline) + Config.namedWalkExtraSeconds
                    nodeCap = Config.namedWalkNodeCap
                } else {
                    result.cutReason = reason
                    result.truncated = true; result.cutShort = true; break
                }
            }
            let visit: Visit<S.Ref>
            if dialogHead < dialogs.count {
                visit = dialogs[dialogHead]; dialogHead += 1
            } else if head < queue.count && queue[head].depth == 1 {
                visit = queue[head]; head += 1
            } else if hint.tabs && toolbarHead < toolbar.count {
                visit = toolbar[toolbarHead]; toolbarHead += 1
            } else if !hint.tabs && !page.isEmpty && now < deadline - 0.030 && result.nodes < nodeCap * 4 / 5 {
                visit = page.removeLast()
            } else if toolbarHead < toolbar.count && (!page.isEmpty || head == queue.count) {
                visit = toolbar[toolbarHead]; toolbarHead += 1
            } else if head < queue.count {
                visit = queue[head]; head += 1
            } else {
                visit = page.removeLast()
            }
            let el = visit.ref, depth = visit.depth, parentRole = visit.parent
            let container = visit.container, inWeb = visit.web
            result.nodes += 1
            guard let (raw, children) = source.read(el) else { continue }
            let node = raw.usable
            let dialog = isBrowserWindow && (visit.dialog || node.role == kAXSheetRole ||
                node.subrole == kAXDialogSubrole || node.subrole == kAXSystemDialogSubrole)
            if node.role == kAXMenuBarRole || (node.role == kAXMenuRole &&
                ![kAXPopUpButtonRole, kAXComboBoxRole, kAXMenuButtonRole].contains(parentRole)) { continue }
            // A browser's tab strip: every tab is a page title, which is never sent (plan section 5).
            if parentRole == kAXTabGroupRole, node.role == kAXRadioButtonRole { continue }
            let onScreen = node.frame.map(isRowVisible) ?? true
            if isBrowserWindow, onScreen, !dialog, !inWeb, node.role == "AXWebArea", result.pageRoot == nil {
                result.pageRoot = el
            }
            let tooSmall = node.frame.map { $0.width < 4 || $0.height < 4 } ?? false
            if node.subrole == "AXSecureTextField" { result.hasSecureField = true }
            let editable = textRoles.contains(node.role) || node.subrole == "AXSearchField" || node.subrole == "AXSecureTextField"
            // Suppress recognised text and nested labels that would recreate disabled targets.
            if editable || !node.enabled, onScreen, let frame = node.frame { result.shields.append(frame) }
            guard node.enabled, !isBrowserWindow || node.subrole != "AXSecureTextField" else { continue }
            // A row is the selectable unit; its cells are not offered again.
            let selectableRow = (node.role == kAXRowRole || (node.role == kAXCellRole && parentRole != kAXRowRole)) && node.enabled
            // Roles that are pressable by definition skip the action query (one IPC per node);
            // static text, images, and containers never get it; other roles ask.
            let pressable: Bool
            if !node.enabled || containerRoles.contains(node.role) || node.role == kAXStaticTextRole || node.role == kAXImageRole || editable || selectableRow {
                pressable = false
            } else if alwaysPressable.contains(node.role) {
                pressable = true
            } else {
                pressable = !Set(source.actions(el)).isDisjoint(with: pressActions)
            }
            let candidate = node.enabled && (pressable || editable || selectableRow)
            if candidate, let frame = node.frame, !tooSmall {
                let text = label(for: node, children: children, in: source)
                let role = AX.normalizeRole(node.role, subrole: node.subrole)
                let where_ = gridWord(frame, in: windowFrame ?? display)
                var e = Element(id: "", role: role, text: String(text.prefix(Config.maxElementTextChars)), where: where_, editable: editable,
                                secure: node.subrole == "AXSecureTextField", frame: frame, container: container)
                if role == "checkbox" || role == "radio" { e.checked = node.value.map { $0 == "1" } }
                // Page content outranks browser chrome when the element cap bites.
                let matches = onScreen && !e.secure && hint.matches(e.text)
                if matches, result.targetMs == nil { result.targetMs = (Mono.now() - t0) * 1000 }
                let f = Found(element: e, ref: el, key: "\(role)|\(e.text)|\(Int(frame.x)),\(Int(frame.y)),\(Int(frame.width)),\(Int(frame.height))",
                              priority: dialog ? -2 : matches ? -1 : (!isBrowserWindow || inWeb != hint.tabs ? 0 : 1))
                if onScreen {
                    if inWeb, !e.secure, result.firstPageControlMs == nil { result.firstPageControlMs = (Mono.now() - t0) * 1000 }
                    found.append(f)
                }
                else if pressable, !text.isEmpty { offscreen.append(f) }
            }
            if node.role == kAXStaticTextRole, onScreen, !tooSmall, let frame = node.frame, let text = node.value ?? node.title, !text.isEmpty,
               result.texts.count < Config.maxTexts {
                result.texts.append(TextLine(text: clean(text), confidence: 1, frame: frame))
            }
            // Children: a container is never a candidate, but what is inside it is. Off-screen
            // subtrees are not walked (their pressables surface through the off-screen list only
            // when the node itself was read). A text area's content is never walked.
            if depth < 40, onScreen || node.frame == nil, !editable || node.role == kAXComboBoxRole {
                // A named list, table, outline, or group names its descendants' container.
                var named = container
                if [kAXPopUpButtonRole, kAXComboBoxRole, kAXMenuButtonRole].contains(node.role) {
                    named = node.title ?? node.description ?? node.placeholder
                }
                if listRoles.contains(node.role) || node.role == kAXGroupRole || node.role == kAXScrollAreaRole,
                   let name = (node.description ?? node.title)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty, name.count <= 30 {
                    named = name
                }
                let web = inWeb || node.role == "AXWebArea"
                let pageStart = page.count
                for c in children {
                    let child = Visit(ref: c, depth: depth + 1, parent: node.role, container: named, web: web, dialog: dialog)
                    if dialog { dialogs.append(child) }
                    else if isBrowserWindow && (web || (depth > 0 && preferred(c, depth))) { page.append(child) }
                    else if isBrowserWindow && (node.role == kAXToolbarRole || node.role == kAXTabGroupRole) { toolbar.append(child) }
                    else { queue.append(child) }
                }
                if page.count > pageStart + 1 { page[pageStart...].reverse() }
            }
        }

        // Reading order: rows by y (24 pt bands), then x; in a browser, page content first.
        found.sort { a, b in
            if a.priority != b.priority { return a.priority < b.priority }
            let ra = Int(a.element.frame.y / 24), rb = Int(b.element.frame.y / 24)
            return ra != rb ? ra < rb : a.element.frame.x < b.element.frame.x
        }
        // Dedupe by (role, text, frame), then collapse identical descriptions (role, text, where).
        var seenKeys = Set<String>()
        var seenDesc: [String: Int] = [:]
        var kept: [Found<S.Ref>] = []
        for f in found {
            guard seenKeys.insert(f.key).inserted else { continue }
            let desc = "\(f.element.role)|\(f.element.text)|\(f.element.where)"
            if let first = seenDesc[desc] {
                result.collapsed += 1; kept[first].element.hasTwin = true
                if f.element.text.isEmpty, !f.element.editable {
                    var e = f.element
                    e.id = String(format: "u%02d", result.unnamed.count + 1)
                    result.unnamed.append(e); result.refs[e.id] = f.ref
                }
                continue
            }
            seenDesc[desc] = kept.count
            kept.append(f)
            if kept.count >= Config.maxElements { result.truncated = result.truncated || kept.count < found.count; break }
        }
        for (i, f) in kept.enumerated() {
            var e = f.element
            e.id = String(format: "e%02d", i + 1)
            result.elements.append(e)
            result.refs[e.id] = f.ref
        }
        // Off-screen pressables: labelled, deduped by role+label, minus labels already visible.
        let visibleLabels = Set(result.elements.map { "\($0.role)|\($0.text.lowercased())" })
        var seenOff = Set<String>()
        for f in offscreen {
            let k = "\(f.element.role)|\(f.element.text.lowercased())"
            guard !visibleLabels.contains(k), seenOff.insert(k).inserted else { continue }
            var e = f.element
            e.id = String(format: "o%03d", result.offscreen.count + 1)
            result.offscreen.append(e)
            result.refs[e.id] = f.ref
            if result.offscreen.count >= Config.maxOffscreenElements { break }
        }
        result.tookMs = (Mono.now() - t0) * 1000
        return result
    }

    // MARK: Labels

    /// Title, else description, else placeholder (fields), else adopted static text from shallow
    /// children, capped (plan section 5).
    static func label<S: AXTreeSource>(for node: AXNode, children: [S.Ref], in source: S) -> String {
        // Window controls carry no title; their subrole is the label.
        switch node.subrole {
        case "AXCloseButton": return Element.closeWindowLabel
        case "AXMinimizeButton": return "minimize window"
        case "AXFullScreenButton": return "full screen"
        case "AXZoomButton": return "zoom window"
        default: break
        }
        if let t = node.title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { return clean(t) }
        if let d = node.description?.trimmingCharacters(in: .whitespacesAndNewlines), !d.isEmpty { return clean(d) }
        if textRoles.contains(node.role), let p = node.placeholder?.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty { return clean(p) }
        if node.role == kAXStaticTextRole || node.role == kAXMenuItemRole || node.role == "AXLink" || node.role == kAXButtonRole,
           let v = node.value?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty, !textRoles.contains(node.role) { return clean(v) }
        // Adopt shallow static text children (two levels), in order. Never for text fields: their
        // content is the user's, and a note body would cost dozens of calls.
        if textRoles.contains(node.role) { return "" }
        var parts: [String] = []
        var queue: [(S.Ref, Int)] = children.prefix(8).map { ($0, 1) }
        var visited = 0
        while !queue.isEmpty, visited < 12, parts.joined(separator: " ").count < Config.maxAdoptedLabelChars {
            let (c, d) = queue.removeFirst()
            visited += 1
            // One multi-attribute read per child: a labelled child (a cell with a description, a
            // static text with a value) contributes and is not descended into.
            guard let (child, grandchildren) = source.read(c) else { continue }
            let own = [child.title, child.description, child.role == kAXStaticTextRole ? child.value : nil]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
            if let own { parts.append(own) }
            else if d < 3, child.role != kAXTextAreaRole { for g in grandchildren.prefix(6) { queue.append((g, d + 1)) } }
        }
        return clean(String(parts.joined(separator: " ").prefix(Config.maxAdoptedLabelChars)))
    }

    static let emailPattern = try! NSRegularExpression(pattern: "[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}")

    /// Whitespace folded; email addresses never leave the machine (plan section 5).
    static func clean(_ s: String) -> String {
        let folded = s.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "  ", with: " ")
        return emailPattern.stringByReplacingMatches(in: folded, range: NSRange(folded.startIndex..., in: folded), withTemplate: "email")
    }

    // MARK: Geometry

    static func displayFrame() -> Frame {
        // AX coordinates: origin at the top-left of the primary display, y down.
        let all = NSScreen.screens
        guard let primary = all.first else { return Frame(x: 0, y: 0, width: 4000, height: 3000) }
        var minX = Double.infinity, minY = Double.infinity, maxX = -Double.infinity, maxY = -Double.infinity
        for s in all {
            let f = s.frame
            let top = primary.frame.height - f.maxY
            minX = min(minX, f.minX); maxX = max(maxX, f.maxX)
            minY = min(minY, top); maxY = max(maxY, top + f.height)
        }
        return Frame(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    static func intersect(_ a: Frame, _ b: Frame) -> Frame {
        let x0 = max(a.x, b.x), y0 = max(a.y, b.y)
        let x1 = min(a.x + a.width, b.x + b.width), y1 = min(a.y + a.height, b.y + b.height)
        return Frame(x: x0, y: y0, width: max(0, x1 - x0), height: max(0, y1 - y0))
    }

    static func overlaps(_ a: Frame, _ b: Frame) -> Bool {
        a.x < b.x + b.width && a.x + a.width > b.x && a.y < b.y + b.height && a.y + a.height > b.y
    }

    /// 3x3 grid word for a frame's centre inside `container`.
    public static func gridWord(_ f: Frame, in container: Frame) -> String {
        ScreenGrid.word(f, in: container)
    }
}
