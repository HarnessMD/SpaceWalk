import Foundation

/// A catalog command bound to the user's own words. Only identifiers go into action history.
public enum PIMWorkflow: Codable, Sendable, Equatable {
    case compose(ComposeRequest)
    case newNote(String), capture(String), openNote(String), searchNotes(String), append(title: String, text: String)
    case reminder(text: String, due: Date?, list: String?), remindersToday
    case agenda, nextMeeting, join, event(title: String, start: Date, minutes: Int)
    case inbox, searchMail(String), draft(person: String, subject: String, text: String), reply(String), send

    private var descriptor: (id: String, slots: [String: String], label: String) {
        switch self {
        case .compose(let plan): return (plan.id, [:], plan.steps.joined(separator: " → "))
        case .newNote(let title): return ("note.new", ["title": title], "Create note")
        case .capture(let text): return ("note.capture", ["text": text], "Take a note")
        case .openNote(let title): return ("note.open", ["title": title], "Open note")
        case .searchNotes(let query): return ("note.search", ["query": query], "Search Notes")
        case .append(let title, let text): return ("note.append", ["title": title, "text": text], "Append to note")
        case .reminder(let text, let due, let list):
            var fields = ["text": text]
            fields["datetime"] = due?.ISO8601Format()
            fields["list"] = list
            return (due != nil ? "rem.due" : list != nil ? "rem.list" : "rem.add", fields, "Add reminder")
        case .remindersToday: return ("rem.today", [:], "Show today’s reminders")
        case .agenda: return ("cal.today", [:], "Show today’s agenda")
        case .nextMeeting: return ("cal.next", [:], "Show next meeting")
        case .join: return ("cal.join", [:], "Open meeting link")
        case .event(let title, let start, let minutes):
            return ("cal.new", ["title": title, "datetime": start.ISO8601Format(), "duration": String(minutes * 60)], "Create event")
        case .inbox: return ("mail.inbox", [:], "Open inbox")
        case .searchMail(let query): return ("mail.search", ["query": query], "Search Mail")
        case .draft(let person, let subject, let text):
            return ("mail.draft", ["person": person, "subject": subject, "text": text], "Draft email")
        case .reply(let text): return ("mail.reply", ["text": text], "Draft reply")
        case .send: return ("mail.send", [:], "Send current email")
        }
    }

    public var id: String { descriptor.id }
    public var slots: [String: String] { descriptor.slots }
    var label: String { descriptor.label }

    public var bundleID: String {
        switch self {
        case .compose: "" // A compose step pins its own editor.
        case .newNote, .capture, .openNote, .searchNotes, .append: "com.apple.Notes"
        case .reminder, .remindersToday: "com.apple.reminders"
        case .agenda, .nextMeeting, .join, .event: "com.apple.iCal"
        case .inbox, .searchMail, .draft, .reply, .send: "com.apple.mail"
        }
    }

    public init?(id: String, slots: [String: String], now: Date = Date(), calendar: Calendar = .current) {
        guard slots.values.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !$0.contains("\0") }) else { return nil }
        let text = slots["text"], title = slots["title"], query = slots["query"]
        let time = slots["datetime"].flatMap { PIMTime.date($0, now: now, calendar: calendar) }
        switch id {
        case "note.new": guard let title else { return nil }; self = .newNote(title)
        case "note.capture": guard let text else { return nil }; self = .capture(text)
        case "note.open": guard let title else { return nil }; self = .openNote(title)
        case "note.search": guard let query else { return nil }; self = .searchNotes(query)
        case "note.append": guard let title, let text else { return nil }; self = .append(title: title, text: text)
        case "rem.add", "rem.due", "rem.list":
            guard let text else { return nil }
            self = .reminder(text: text, due: time, list: slots["list"])
        case "rem.today": self = .remindersToday
        case "cal.today": self = .agenda
        case "cal.next": self = .nextMeeting
        case "cal.join": self = .join
        case "cal.new":
            guard let title, let time, let duration = slots["duration"], let minutes = PIMTime.minutes(duration) else { return nil }
            self = .event(title: title, start: time, minutes: minutes)
        case "mail.inbox": self = .inbox
        case "mail.search": guard let query else { return nil }; self = .searchMail(query)
        case "mail.draft":
            guard let person = slots["person"], let subject = slots["subject"], let text,
                  !person.contains(where: \.isNewline), !subject.contains(where: \.isNewline) else { return nil }
            self = .draft(person: person, subject: subject, text: text)
        case "mail.reply": guard let text else { return nil }; self = .reply(text)
        case "mail.send": self = .send
        default: return nil
        }
        guard id == self.id, slots.keys == self.slots.keys else { return nil }
    }

    public func candidate(on screen: Observation) -> Candidate {
        Candidate(id: id, snapshotId: screen.snapshotId, action: .pim(self), expectedPostcondition: label)
    }
}

public struct PIMRegistry: Sendable {
    public init() {}

    public func match(_ raw: String) -> (id: String, slots: [String: String])? {
        guard let flow = PIMWorkflow.match(raw) else { return nil }
        return (flow.id, flow.slots)
    }

    public func candidate(id: String, slots: [String: String], on screen: Observation) -> Candidate? {
        guard let flow = PIMWorkflow(id: id, slots: slots), !screen.unavailable, !screen.blackedOut,
              screen.app.bundleId != Config.lockScreenBundleId else { return nil }
        switch flow {
        case .send, .reply: guard screen.app.bundleId == flow.bundleID else { return nil }
        default: break
        }
        return flow.candidate(on: screen)
    }
}
