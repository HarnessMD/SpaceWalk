import XCTest
@testable import JevMac

final class WayBackTests: XCTestCase {
    func testTypingRequiresReadableUnchangedValue() {
        XCTAssertTrue(WayBack.sameText(1, 1))
        XCTAssertFalse(WayBack.sameText(1, 2))
        XCTAssertFalse(WayBack.sameText(nil, nil))
    }
}

extension WayBackTests {
    func testOppositeScroll() {
        XCTAssertEqual(WayBack.Motion(.scroll(direction: .down, amount: .page))?.opposite, .lines(-18))
        XCTAssertEqual(WayBack.Motion(.workflow(.edge(.top)))?.opposite, .page(up: false, edge: true))
    }
}

extension WayBackTests {
    func testFileRecovery() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let old = dir.resolvingSymlinksInPath().appendingPathComponent("a").path
        let new = old + "b"
        XCTAssertTrue(fm.createFile(atPath: old, contents: nil))
        let file = try XCTUnwrap(FinderMove(old))
        try fm.moveItem(atPath: old, toPath: new)
        XCTAssertTrue(file.record())
        XCTAssertTrue(fm.createFile(atPath: old, contents: nil))
        XCTAssertFalse(file.restore(redo: false))
        try fm.removeItem(atPath: old)
        XCTAssertTrue(file.restore(redo: false))
        XCTAssertTrue(file.restore(redo: true))
        try fm.moveItem(atPath: new, toPath: new + "c")
        XCTAssertFalse(file.restore(redo: false))
    }
}

extension WayBackTests {
    func testWindowLossRequiresDisappearance() {
        XCTAssertTrue(WayBack.closedWindow(before: 2, after: 1, disappeared: true))
        XCTAssertFalse(WayBack.closedWindow(before: 2, after: 1, disappeared: false))
    }
}
