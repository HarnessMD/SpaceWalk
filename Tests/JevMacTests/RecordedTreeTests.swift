import Foundation
import Testing
@testable import JevCore
@testable import JevMac

/// The walk over a hand-built window, with no live accessibility access.
struct RecordedTreeTests {
    typealias Entry = RecordedAXTree.Entry

    static func entry(_ role: String, title: String? = nil, subrole: String? = nil, value: String? = nil, placeholder: String? = nil, enabled: Bool = true,
                      _ x: Double, _ y: Double, _ w: Double, _ h: Double, children: [Int] = []) -> Entry {
        Entry(node: AXNode(role: role, subrole: subrole, title: title, value: value, placeholder: placeholder, enabled: enabled,
                           frame: Frame(x: x, y: y, width: w, height: h)), actions: [], children: children)
    }

    static let tree = RecordedAXTree(app: "Sample", bundleId: "com.example.sample", display: Frame(x: 0, y: 0, width: 1000, height: 800), nodes: [
        entry("AXWindow", title: "Sample", 100, 100, 600, 400, children: [1, 2, 3, 4, 5, 6, 7, 9]),
        entry("AXButton", title: "Save", 600, 440, 80, 24),
        entry("AXButton", title: "Old", enabled: false, 500, 440, 80, 24),
        entry("AXTextField", subrole: "AXSecureTextField", placeholder: "PIN", 120, 200, 200, 24),
        entry("AXButton", 120, 120, 80, 24, children: [8]),
        entry("AXButton", title: "Below", 120, 900, 80, 24),
        entry("AXButton", title: "Write to ann@example.com", 300, 120, 200, 24),
        entry("AXStaticText", value: "Just text", 120, 300, 200, 20),
        entry("AXStaticText", value: "Adopted", 122, 122, 70, 20),
        entry("AXButton", title: "Send", 500, 400, 80, 24),
    ])

    @Test func walkReadsARecordedTree() {
        let r = Self.tree.walk()
        #expect(r.elements.map(\.text) == ["Adopted", "Write to email", "PIN", "Save"], "reading order, adopted label, masked email, no disabled button")
        #expect(r.elements.map(\.id) == ["e01", "e02", "e03", "e04"])
        #expect(r.elements[2].secure)
        #expect(r.offscreen.map(\.text) == ["Below"])
        #expect(r.refs["e04"] == 1)
        #expect(r.withheld.map(\.id) == ["w01"] && r.refs["w01"] == nil, "named for the card, but the executor cannot resolve it")
        #expect(r.withheld.map(\.text) == ["Send"], "denied controls are reported, never offered")
        #expect(!r.truncated)
    }

    @Test func recordingKeepsTheWalkTheSame() throws {
        let copy = RecordedAXTree.record(Self.tree, root: 0, app: "Sample", bundleId: "com.example.sample", display: Self.tree.display)
        #expect(copy.nodes.count == Self.tree.nodes.count)
        let decoded = try JSONDecoder().decode(RecordedAXTree.self, from: JSONEncoder().encode(copy))
        #expect(decoded.walk().elements == Self.tree.walk().elements)
    }

    @Test func anInfinitePositionIsNotAnElementAndDoesNotCrash() throws {
        var tree = Self.tree
        tree.nodes[1].node.frame?.x = .infinity
        #expect(tree.walk().elements.map(\.text) == ["Adopted", "Write to email", "PIN"])
        let saved = RecordedAXTree.record(tree, root: 0, app: "", bundleId: "", display: tree.display)
        #expect(throws: Never.self) { try JSONEncoder().encode(saved) }
    }

    @Test func recordingStopsAtTheNodeCap() {
        let wide = RecordedAXTree(app: "Wide", bundleId: "", display: Self.tree.display,
                                  nodes: [Self.entry("AXWindow", 0, 0, 900, 700, children: Array(1...5000))] + (1...5000).map { _ in Self.entry("AXGroup", 0, 0, 10, 10) })
        #expect(RecordedAXTree.record(wide, root: 0, app: "", bundleId: "", display: wide.display).nodes.count == Config.walkNodeCap)
        #expect(wide.walk().truncated)
    }
}
