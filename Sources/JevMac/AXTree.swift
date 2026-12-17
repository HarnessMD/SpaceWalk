import ApplicationServices
import Foundation
import JevCore

/// What the walk reads from one accessibility node.
public struct AXNode: Codable, Sendable, Equatable {
    public var role: String
    public var subrole: String?
    public var title: String?
    public var description: String?
    public var value: String?          // static text and toggle state only: any other value is the user's content
    public var placeholder: String?
    public var enabled = true
    public var frame: Frame?

    /// System Settings reports some controls at an infinite position (seen on macOS 26, Appearance).
    /// Such a frame cannot be clicked, compared or saved, so it counts as no frame.
    var usable: AXNode {
        guard let f = frame, ![f.x, f.y, f.width, f.height].allSatisfy({ $0.isFinite && abs($0) < 1_000_000 }) else { return self }
        var node = self
        node.frame = nil
        return node
    }
}

/// Where the walk gets its nodes: the live accessibility API, or a recorded tree.
public protocol AXTreeSource {
    associatedtype Ref
    func read(_ ref: Ref) -> (node: AXNode, children: [Ref])?
    func actions(_ ref: Ref) -> [String]
}

public struct LiveAXTree: AXTreeSource {
    public init() {}

    public func actions(_ ref: AXUIElement) -> [String] { AX.actions(ref) }

    /// One IPC per node through `AXUIElementCopyMultipleAttributeValues`.
    public func read(_ el: AXUIElement) -> (node: AXNode, children: [AXUIElement])? {
        AX.callCount += 1
        var values: CFArray?
        let names = AXWalker.attributes as CFArray
        guard AXUIElementCopyMultipleAttributeValues(el, names, AXCopyMultipleAttributeOptions(rawValue: 0), &values) == .success,
              let arr = values as? [AnyObject], arr.count == AXWalker.attributes.count else { return nil }
        func str(_ i: Int) -> String? {
            let v = arr[i]
            if let s = v as? String { return s }
            if let n = v as? NSNumber { return n.stringValue }
            if let a = v as? NSAttributedString { return a.string }
            return nil
        }
        func els(_ i: Int) -> [AXUIElement] { (arr[i] as? [AXUIElement]) ?? [] }
        let role = str(0) ?? ""
        var frame: Frame?
        if CFGetTypeID(arr[5]) == AXValueGetTypeID(), CFGetTypeID(arr[6]) == AXValueGetTypeID() {
            var p = CGPoint.zero, s = CGSize.zero
            if AXValueGetValue(arr[5] as! AXValue, .cgPoint, &p), AXValueGetValue(arr[6] as! AXValue, .cgSize, &s) {
                frame = Frame(x: p.x, y: p.y, width: s.width, height: s.height)
            }
        }
        var children = els(7)
        if AXWalker.listRoles.contains(role), children.count > 24, let visible = AX.attr(el, kAXVisibleChildrenAttribute) as? [AXUIElement], !visible.isEmpty {
            children = visible
        }
        var value: String? = nil
        if role == kAXStaticTextRole, let v = AX.string(el, kAXValueAttribute) { value = String(v.prefix(120)) }
        if role == kAXCheckBoxRole || role == kAXRadioButtonRole {
            value = AX.bool(el, kAXValueAttribute).map { $0 ? "1" : "0" }
        }
        let node = AXNode(role: role, subrole: str(1), title: str(2), description: str(3), value: value, placeholder: str(8),
                          enabled: (arr[4] as? NSNumber)?.boolValue ?? true, frame: frame)
        return (node, children)
    }
}

/// A saved accessibility tree: one window, as the walk would have read it. Nodes name their
/// children by index, and node 0 is the window.
public struct RecordedAXTree: AXTreeSource, Codable, Sendable {
    public struct Entry: Codable, Sendable {
        public var node: AXNode
        public var actions: [String]
        public var children: [Int]
    }

    public var app: String
    public var bundleId: String
    public var display: Frame
    public var nodes: [Entry]

    public init(app: String, bundleId: String, display: Frame, nodes: [Entry]) {
        self.app = app; self.bundleId = bundleId; self.display = display; self.nodes = nodes
    }

    public func read(_ ref: Int) -> (node: AXNode, children: [Int])? {
        nodes.indices.contains(ref) ? (nodes[ref].node, nodes[ref].children) : nil
    }

    public func actions(_ ref: Int) -> [String] { nodes.indices.contains(ref) ? nodes[ref].actions : [] }

    public func walk() -> AXWalker.Walk<Int> {
        guard let window = nodes.first else { return .init() }
        return AXWalker.walk(self, root: 0, windowFrame: window.node.frame, display: display, isBrowser: Browser.isBrowser(bundleId))
    }

    /// Saves the tree under `root`, breadth first, up to the walk's own node cap. It has no time
    /// cap, so a slow app is saved whole.
    public static func record<S: AXTreeSource>(_ source: S, root: S.Ref, app: String, bundleId: String, display: Frame) -> RecordedAXTree {
        var out = RecordedAXTree(app: app, bundleId: bundleId, display: display, nodes: [])
        var queue: [(ref: S.Ref, parent: Int?)] = [(root, nil)]
        var head = 0
        while head < queue.count, out.nodes.count < Config.walkNodeCap {
            let (ref, parent) = queue[head]; head += 1
            guard let (node, children) = source.read(ref) else { continue }
            let index = out.nodes.count
            out.nodes.append(Entry(node: node.usable, actions: source.actions(ref), children: []))
            if let parent { out.nodes[parent].children.append(index) }
            for c in children { queue.append((c, index)) }
        }
        return out
    }
}
