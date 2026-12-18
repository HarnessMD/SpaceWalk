import Foundation
import Testing
@testable import JevCore

struct PIMTests {
    @Test func notesRunOnceWithoutADecision() async {
        let screen = TypedScreen([])
        let decider = ScriptedDecider([.fail]) { Issue.record("Unexpected model call") }
        let loop = TypedLoop(perception: screen, decider: EverydayDecider(inner: decider)) { pick in
            var result = screen.run(pick.candidate, nil, false)
            result.verification.outcome = .verified
            return result
        }
        #expect(await loop.start("Okay, can you make a note named Trip?") == .done)
        #expect(await loop.start("take a note that pack  shoes and send this email") == .done)
        #expect(screen.state.withLock { $0.ran } == ["note.new", "note.capture"])
        #expect(PIMWorkflow.match("open the Notes app and create a new note") == nil)
        #expect(PIMWorkflow.match("add milk to my Groceries note") == .append(title: "Groceries", text: "milk"))
    }

    @Test func reminders() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let reminder = PIMWorkflow.match("Okay, can you remind me in ten minutes to stretch?", now: now)
        #expect(reminder == .reminder(text: "stretch", due: now.addingTimeInterval(600), list: nil))
        #expect(PIMWorkflow.match("put print tickets on Travel in Reminders") == .reminder(text: "print tickets", due: nil, list: "Travel"))
        #expect(PIMWorkflow.match("remind me to stretch at 25:70") == nil)
    }

    @Test func localMeeting() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Asia/Kolkata"))
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 23)))
        let start = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 19, hour: 9)))
        let event = PIMWorkflow.match("Book thirty minutes for planning at nine tomorrow morning", now: now, calendar: calendar)
        #expect(event == .event(title: "planning", start: start, minutes: 30))
        #expect(PIMWorkflow.match("what’s my next meeting") == .nextMeeting)
    }

    @Test func draftAndSendAreSeparate() {
        let draft = PIMWorkflow.match("draft an email to Jo titled Trip saying I booked it and send this email")
        #expect(draft == .draft(person: "Jo", subject: "Trip", text: "I booked it and send this email"))
        #expect(PIMWorkflow.match("could you send this message now in Apple Mail?") == .send)
        #expect(PIMWorkflow(id: "mail.send", slots: ["text": "send this email"]) == nil)
        #expect(PIMWorkflow.match("send this message") == nil)
    }
}
