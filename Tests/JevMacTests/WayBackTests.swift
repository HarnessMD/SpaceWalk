import XCTest
@testable import JevMac

final class WayBackTests: XCTestCase {
    func testTypingRequiresReadableUnchangedValue() {
        XCTAssertTrue(WayBack.sameText(1, 1))
        XCTAssertFalse(WayBack.sameText(1, 2))
        XCTAssertFalse(WayBack.sameText(nil, nil))
    }
}
