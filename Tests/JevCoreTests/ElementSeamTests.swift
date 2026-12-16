import Foundation
import Testing
@testable import JevCore

struct ElementSeamTests {
    @Test func elementsSavedBeforeFromPixelsStillDecode() throws {
        let old = #"{"id":"e01","role":"button","text":"Save","where":"center","editable":false,"secure":false,"frame":{"x":0,"y":0,"width":10,"height":10}}"#
        let e = try JSONDecoder().decode(Element.self, from: Data(old.utf8))
        #expect(e.fromPixels == nil)
        #expect(!String(decoding: try JSONEncoder().encode(e), as: UTF8.self).contains("fromPixels"), "unset, it is not written either")
    }
}
