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
        #expect(r.elements.map(\.text) == ["Adopted", "Write to email", "PIN", "Send", "Save"], "reading order, adopted label, masked email, no disabled button")
        #expect(r.elements.map(\.id) == ["e01", "e02", "e03", "e04", "e05"])
        #expect(r.elements[2].secure)
        #expect(r.offscreen.map(\.text) == ["Below"])
        #expect(r.refs["e05"] == 1)
        #expect(r.refs["e04"] == 9)
        #expect(r.withheld.isEmpty)
        #expect(!r.truncated)
    }

    @Test func onlyEnabledMenuItemsHaveCandidateTitles() {
        let fields: [AnyObject] = ["AXMenuItem" as NSString, "Open…" as NSString, NSNumber(value: false), NSArray()]
        #expect(MenuBar.enabledTitle(fields) == nil)
        var enabled = fields
        enabled[2] = NSNumber(value: true)
        #expect(MenuBar.enabledTitle(enabled) == "Open")
    }

    @Test func disabledControlsStayOutOfRecognisedTargets() throws {
        let line = TextLine(text: "Old", confidence: 1, frame: try #require(Self.tree.nodes[2].node.frame))
        let result = ScreenMerger.merge(Self.tree.walk(), lines: [line], display: Self.tree.display)
        #expect(!result.elements.contains { $0.text == "Old" })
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
        #expect(tree.walk().elements.map(\.text) == ["Adopted", "Write to email", "PIN", "Send"])
        let saved = RecordedAXTree.record(tree, root: 0, app: "", bundleId: "", display: tree.display)
        #expect(throws: Never.self) { try JSONEncoder().encode(saved) }
    }

    @Test func recordingStopsAtTheNodeCap() {
        let wide = RecordedAXTree(app: "Wide", bundleId: "", display: Self.tree.display,
                                  nodes: [Self.entry("AXWindow", 0, 0, 900, 700, children: Array(1...5000))] + (1...5000).map { _ in Self.entry("AXGroup", 0, 0, 10, 10) })
        #expect(RecordedAXTree.record(wide, root: 0, app: "", bundleId: "", display: wide.display).nodes.count == Config.walkNodeCap)
        #expect(wide.walk().truncated && wide.walk().cutShort)
    }

    @Test func everyFieldIsAShieldEvenPastTheElementCap() throws {
        let buttons = (0..<Config.maxElements).map { Self.entry("AXButton", title: "B\($0)", Double($0 % 20) * 40, Double($0 / 20) * 30, 36, 24) }
        let field = Self.entry("AXTextField", 20, 700, 300, 24), off = Self.entry("AXTextField", enabled: false, 400, 700, 300, 24)
        let tree = RecordedAXTree(app: "Full", bundleId: "", display: Self.tree.display,
                                  nodes: [Self.entry("AXWindow", 0, 0, 1000, 800, children: Array(1...(buttons.count + 2)))] + buttons + [field, off])
        let walk = tree.walk()
        #expect(!walk.elements.contains { $0.editable }, "the cap left the field out of the list")
        #expect(walk.shields == [try #require(field.node.frame), try #require(off.node.frame)], "a disabled field still shows what was typed")
        let typed = TextLine(text: "hunter2", confidence: 1, frame: Frame(x: 30, y: 705, width: 50, height: 14))
        #expect(!ScreenMerger.merge(walk, lines: [typed], display: tree.display).elements.contains { $0.text == "hunter2" })
    }

    @Test func aWalkThatWasCutShortTakesNoRecognisedText() {
        var walk = AXWalker.Walk<Int>()
        walk.windowFrame = Frame(x: 0, y: 0, width: 1000, height: 800)
        let line = TextLine(text: "Anything", confidence: 1, frame: Frame(x: 30, y: 405, width: 50, height: 14))
        #expect(ScreenMerger.merge(walk, lines: [line], display: Self.tree.display).elements.map(\.text) == ["Anything"])
        walk.cutShort = true
        #expect(ScreenMerger.merge(walk, lines: [line], display: Self.tree.display).elements.isEmpty)
    }

    @Test func namedControlsRemainAvailableWhenPixelsAddMore() {
        let line = TextLine(text: "Delete", confidence: 1, frame: Frame(x: 300, y: 350, width: 50, height: 14))
        let merged = ScreenMerger.merge(Self.tree.walk(), lines: [line], display: Self.tree.display)
        #expect(merged.withheld.isEmpty)
        #expect(merged.elements.contains { $0.text == "Delete" && $0.fromPixels == true })
    }
}
