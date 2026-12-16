import Testing
@testable import JevCore
@testable import JevMac

/// God's --panel card, item 3: the #66 notice is spoken, so a voice-only user without the panel
/// hears that a command was dropped. Status-menu notices stay silent.
struct SpokenNoticeTests {
    @Test func theDroppedCommandNoticeIsSpoken() {
        let s = CommandSession.droppedSentence("open the notes app")
        #expect(Speaker.phrase(for: .notice(s)) == "I didn't do \"open the notes app\" because you said something else.")
    }

    @Test func statusMenuNoticesStaySilent() {
        for s in ["nothing to undo", "busy, try again in a moment", "switch back to Notes to undo", "confirmation lapsed: Click Send"] {
            #expect(Speaker.phrase(for: .notice(s)) == nil, "\(s)")
        }
    }
}
