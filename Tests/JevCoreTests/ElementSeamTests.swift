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

    @Test func observationsSavedBeforeWithheldStillDecode() throws {
        let old = #"{"snapshotId":"s1","takenAt":1,"app":{"name":"Mail","bundleId":"x","pid":1},"elements":[],"truncated":false,"tookMs":1}"#
        #expect(try JSONDecoder().decode(Observation.self, from: Data(old.utf8)).withheld.isEmpty)
    }

    @Test func withheldControlsSurviveARoundTripAndAreNotElements() throws {
        let send = Element(id: "w01", role: "button", text: "Send", where: "center", editable: false, secure: false, frame: Frame(x: 0, y: 0, width: 10, height: 10))
        let o = Observation(snapshotId: "s1", takenAt: 1, app: AppIdentity(name: "Mail", bundleId: "x", pid: 1), focusedField: nil, elements: [], withheld: [send], truncated: false, tookMs: 1)
        let back = try JSONDecoder().decode(Observation.self, from: JSONEncoder().encode(o))
        #expect(back.withheld == [send])
        #expect(back.elements.isEmpty && back.offscreen.isEmpty)
    }

    /// The deny list matches parts of words on purpose. Withholding too much costs a confirmation;
    /// missing one of these sends or deletes something.
    @Test(arguments: ["Send", "Resend", "Send Later", "Undelete", "Payment", "Wallet & Apple Pay"]) func denyTermsMatchInsideWords(label: String) {
        #expect(Config.isDenied(text: label))
    }

    @Test func perceptionThatOnlyKnowsTheFrontAppNeverPassesItOffAsThePinnedOne() async {
        let mail = AppIdentity(name: "Mail", bundleId: "com.apple.mail", pid: 2), notes = AppIdentity(name: "Notes", bundleId: "com.apple.Notes", pid: 3)
        let p = FakePerception(app: mail)
        #expect(await p.observe(app: nil).app == mail)
        #expect(await !p.observe(app: mail).unavailable)
        let o = await p.observe(app: notes)
        #expect(o.unavailable && o.app == notes && o.elements.isEmpty)
    }
}
