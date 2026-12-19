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
