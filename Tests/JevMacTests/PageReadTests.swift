import Foundation
import Testing
@testable import JevCore
@testable import JevMac

struct PageReadTests {
    private static let tree = RecordedTreeTests.tree
    @Test func browserReadsSheetAndDeepPageBeforeWideToolbar() {
        let filler = Array(9..<(9 + Config.walkNodeCap))
        var tree = Self.tree
        tree.bundleId = "com.google.Chrome"
        tree.nodes = [
            RecordedTreeTests.entry("AXWindow", 0, 0, 900, 700, children: [1, 2, 3]),
            RecordedTreeTests.entry("AXToolbar", 0, 0, 900, 40, children: filler),
            RecordedTreeTests.entry("AXGroup", 0, 40, 900, 660, children: [4]),
            RecordedTreeTests.entry("AXSheet", 0, 40, 300, 200, children: [5]),
            RecordedTreeTests.entry("AXWebArea", 0, 40, 900, 660, children: [6]),
            RecordedTreeTests.entry("AXButton", title: "Cancel", 10, 80, 80, 24),
            RecordedTreeTests.entry("AXGroup", 0, 40, 900, 660, children: [7]),
            RecordedTreeTests.entry("AXButton", title: "Details", 10, 60, 80, 24),
            RecordedTreeTests.entry("AXButton", title: "Back", 10, 10, 80, 24)
        ] + Array(repeating: RecordedTreeTests.entry("AXGroup", 0, 0, 10, 10), count: filler.count)
        // Same breadth-first schedule as the original window walk.
        let baseline = AXWalker.walk(tree, root: 0, windowFrame: tree.nodes[0].node.frame,
                                     display: tree.display, isBrowser: false)
        let cold = PageRead.$request.withValue("click Details") { tree.walk() }
        #expect(!baseline.elements.contains { $0.text == "Details" })
        print("wide toolbar before cut=\(baseline.cutReason ?? "none") target=missing ms=\(baseline.tookMs), after cut=\(cold.cutReason ?? "none") target_ms=\(cold.targetMs ?? -1)")
        #expect(cold.elements.map(\.text) == ["Cancel", "Details"])
        #expect(cold.firstPageControlMs != nil)
        #expect(cold.cutShort && cold.truncated && cold.cutReason == "nodes")

        // With an unmarked group instead of a toolbar, only the current
        // focus path distinguishes the deep web branch from its siblings.
        tree.nodes[1].node.role = "AXGroup"
        let focused = AXWalker.walk(tree, root: 0, windowFrame: tree.nodes[0].node.frame, display: tree.display,
                                    isBrowser: true, start: Mono.now(), preferred: { child, depth in child == 4 && depth == 1 })
        #expect(focused.elements.map(\.text) == ["Cancel", "Details"])

        let expired = AXWalker.walk(tree, root: 0, windowFrame: tree.nodes[0].node.frame, display: tree.display,
                                    isBrowser: true, start: Mono.now() - 1, preferred: { _, _ in false })
        #expect(expired.cutReason == "time" && expired.cutShort && expired.nodes == 0)

        tree.nodes[1].node.role = "AXToolbar"
        tree.nodes[1].children = [8]
        tree.nodes[4].children += filler
        let dense = tree.walk()
        #expect(dense.elements.map(\.text) == ["Cancel", "Details", "Back"])
        #expect(dense.nodes == Config.walkNodeCap)

        tree.nodes[2].node.frame?.y = 1200
        let hidden = AXWalker.walk(tree, root: 0, windowFrame: tree.nodes[0].node.frame, display: tree.display,
                                   isBrowser: true, start: Mono.now(), preferred: { child, _ in child == 4 })
        #expect(hidden.firstPageControlMs == nil)
        #expect(hidden.elements.map(\.text) == ["Cancel", "Back"])
    }
}

extension PageReadTests {
    @Test func namedMissContinuesWithoutRestartAndSurvivesElementCap() {
        var tree = Self.tree
        tree.bundleId = "com.apple.Safari"
        let count = Config.walkNodeCap + 50
        tree.nodes = [
            RecordedTreeTests.entry("AXWindow", 0, 0, 900, 700, children: [1]),
            RecordedTreeTests.entry("AXWebArea", 0, 0, 900, 700, children: Array(2..<(count + 2)))
        ]
        for i in 0..<count {
            if i < Config.maxElements {
                tree.nodes.append(RecordedTreeTests.entry("AXButton", title: "Item \(i)", 20, 20, 80, 24))
            } else {
                tree.nodes.append(RecordedTreeTests.entry("AXGroup", 0, 0, 20, 24))
            }
        }
        tree.nodes[count + 1] = RecordedTreeTests.entry("AXButton", title: "Details", 50, 650, 90, 24)
        let before = AXWalker.walk(tree, root: 0, windowFrame: tree.nodes[0].node.frame,
                                   display: tree.display, isBrowser: false)
        let after = PageRead.$request.withValue("click the Details button") { tree.walk() }
        #expect(before.cutShort && !before.elements.contains { $0.text == "Details" })
        #expect(after.continuedAfter == "nodes" && !after.cutShort)
        #expect(after.nodes == tree.nodes.count && after.targetMs != nil)
        #expect(after.elements.first?.text == "Details")
        let direct = PageRead.$target.withValue("Details") { tree.walk() }
        #expect(direct.continuedAfter == "nodes" && direct.elements.first?.text == "Details")
        #expect(PageRead.target == nil)
        #expect(after.truncated) // Element cap remains in force.
        print("dense page before cut=\(before.cutReason ?? "none") target=missing nodes=\(before.nodes) ms=\(before.tookMs), after cut=\(after.cutReason ?? "none") nodes=\(after.nodes) target_ms=\(after.targetMs ?? -1)")
    }

    @Test func toolbarWinsForTabRequestsOnly() {
        var tree = Self.tree
        tree.bundleId = "com.google.Chrome"
        tree.nodes = [
            RecordedTreeTests.entry("AXWindow", 0, 0, 900, 700, children: [1, 2]),
            RecordedTreeTests.entry("AXWebArea", 0, 40, 900, 660, children: [3]),
            RecordedTreeTests.entry("AXToolbar", 0, 0, 900, 40, children: [4]),
            RecordedTreeTests.entry("AXButton", title: "Details", 10, 60, 80, 24),
            RecordedTreeTests.entry("AXButton", title: "New Tab", 10, 10, 80, 24)
        ]
        #expect(tree.walk().elements.first?.text == "Details")
        let tabs = PageRead.$request.withValue("new tab") { tree.walk() }
        #expect(tabs.elements.first?.text == "New Tab")
        tree.nodes[3] = RecordedTreeTests.entry("AXTextField", subrole: "AXSecureTextField", placeholder: "Details", 10, 60, 80, 24)
        let secure = PageRead.$request.withValue("click Details") { tree.walk() }
        #expect(secure.hasSecureField && secure.shields.count == 1 && secure.targetMs == nil)
        #expect(secure.elements.map(\.text) == ["Details", "New Tab"])
    }
}
