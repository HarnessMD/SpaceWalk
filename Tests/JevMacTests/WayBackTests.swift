import ApplicationServices
import JevCore
import Foundation
import Testing
@testable import JevMac

struct WayBackTests {
    @Test func testTypingRequiresReadableUnchangedValue() {
        #expect(WayBack.sameText(1, 1))
        #expect(!WayBack.sameText(1, 2))
        #expect(!WayBack.sameText(nil, nil))
    }
}

extension WayBackTests {
    @Test func testOppositeScroll() {
        #expect(WayBack.Motion(.scroll(direction: .down, amount: .page))?.opposite == .lines(-18))
        #expect(WayBack.Motion(.workflow(.edge(.top)))?.opposite == .page(up: false, edge: true))
    }
}

extension WayBackTests {
    @Test func testFileRecovery() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let old = dir.resolvingSymlinksInPath().appendingPathComponent("a").path
        let new = old + "b"
        #expect(fm.createFile(atPath: old, contents: nil))
        let file = try #require(FinderMove(old))
        try fm.moveItem(atPath: old, toPath: new)
        #expect(file.record())
        #expect(fm.createFile(atPath: old, contents: nil))
        #expect(!file.restore(redo: false))
        try fm.removeItem(atPath: old)
        #expect(file.restore(redo: false))
        #expect(file.restore(redo: true))
        try fm.moveItem(atPath: new, toPath: new + "c")
        #expect(!file.restore(redo: false))
    }
}

extension WayBackTests {
    @Test func testWindowLossRequiresDisappearance() {
        #expect(WayBack.closedWindow(before: 2, after: 1, disappeared: true))
        #expect(!WayBack.closedWindow(before: 2, after: 1, disappeared: false))
    }
}

extension WayBackTests {
    @Test func testUnconfirmedDispatchRecorded() {
        #expect(WayBack.records(.unknown))
        #expect(WayBack.records(.acknowledged))
        #expect(!WayBack.records(.failed))
    }
}

extension WayBackTests {
    @Test func frontAppFallback() {
        #expect(WayBack.route(.undo(1), last: nil, matches: true, browser: false) == .frontApp)
        #expect(WayBack.route(.undo(1), last: .unavailable, matches: true, browser: false) == .history)
        #expect(WayBack.route(.back, last: nil, matches: true, browser: false) == .frontApp)
        #expect(WayBack.route(.back, last: .edit, matches: true, browser: false) == .frontApp)
        #expect(WayBack.route(.back, last: .activate, matches: true, browser: false) == .history)
        #expect(WayBack.route(.back, last: .edit, matches: false, browser: false) == .blocked)
        #expect(WayBack.route(.back, last: .unavailable, matches: true, browser: true) == .blocked)
    }
}

extension WayBackTests {
    @Test func delayedWindowGuards() {
        let notes = AppIdentity(name: "Notes", bundleId: "com.apple.Notes", pid: 10)
        var relaunched = notes
        relaunched.pid = 11
        #expect(WayBack.canRefresh(notes, notes, initial: 4, latest: 4))
        #expect(!WayBack.canRefresh(notes, relaunched, initial: 4, latest: 4))
        #expect(!WayBack.canRefresh(notes, notes, initial: 4, latest: 5))
    }
}

extension WayBackTests {
    @Test func lateWindowAndTitleNeedTwoMatchingSamples() {
        var samples = WayBack.Settlement()
        let window = AXUIElementCreateApplication(123456)
        func observe(_ window: AXUIElement?, title: Int? = nil, page: Int? = nil) -> Bool {
            samples.observe(window: window, title: title, page: page, tab: nil, count: 0, field: nil)
        }
        #expect(!observe(nil))
        #expect(!observe(window))
        #expect(!observe(window, title: 1, page: 2))
        #expect(observe(window, title: 1, page: 2))
    }
}
