import Testing
import JevCore
@testable import JevMac

/// The stop chime keys on the kill phrase's sentence now that the event carries plain words.
struct CancelReasonChimeTests {
    @Test func onlyTheKillPhrasePlaysTheStopChime() {
        #expect(Speaker.chime(for: .cancelled(reason: CancelReason.killPhrase.sentence)).map { "\($0)" } == "stopped")
        #expect(Speaker.chime(for: .cancelled(reason: CancelReason.mouseCorner.sentence)) == nil)
        #expect(Speaker.chime(for: .cancelled(reason: CancelReason.paused.sentence)) == nil)
        #expect(Speaker.chime(for: .cancelled(reason: "kill phrase")) == nil, "the old token is no longer sent")
    }
}
