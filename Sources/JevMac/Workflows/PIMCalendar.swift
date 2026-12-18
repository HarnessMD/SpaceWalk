import AppKit
import EventKit
import JevCore

extension PIMTask {
    func calendarAction() async throws -> VerificationEvidence {
        if workflow == .agenda {
            try await script("""
            switch view to day view
            view calendar at current date
            return frontmost
            """)
            try await verify("calendar_day") { selected("Day") || selected("Today") }
            return .fieldValue
        }
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else {
            throw PIMFailure("calendar_access", "Calendar access isn’t available.")
        }
        let store = EKEventStore()
        if case .event(let title, let start, let minutes) = workflow {
            guard let destination = store.defaultCalendarForNewEvents, destination.allowsContentModifications else {
                throw PIMFailure("calendar_read_only", "There’s no writable default calendar.")
            }
            let end = start.addingTimeInterval(Double(minutes) * 60)
            let event = EKEvent(eventStore: store)
            event.calendar = destination
            event.title = title
            event.timeZone = .current
            event.startDate = start
            event.endDate = end
            try check()
            try store.save(event, span: .thisEvent)
            guard let id = event.eventIdentifier, let saved = store.event(withIdentifier: id),
                  saved.title == title, saved.startDate == start, saved.endDate == end,
                  saved.calendar.calendarIdentifier == destination.calendarIdentifier else { throw PIMFailure("event_readback") }
            return .fieldValue
        }

        let now = Date()
        let predicate = store.predicateForEvents(withStart: now, end: now.addingTimeInterval(90 * 86400), calendars: nil)
        let upcoming = store.events(matching: predicate).filter { event in
            !event.isAllDay && event.startDate >= now && event.status != .canceled &&
            event.attendees?.contains(where: { $0.isCurrentUser && $0.participantStatus == .declined }) != true
        }.sorted { $0.startDate < $1.startDate }
        if workflow == .join {
            guard let target = upcoming.lazy.compactMap(Self.meetingLink).first else {
                throw PIMFailure("no_link", "I couldn’t find an upcoming meeting link.")
            }
            try check()
            guard await Apps.open(url: target, inAppAt: nil) else { throw PIMFailure("opening_link") }
            try await verify("meeting_page") {
                let pid = Apps.frontmost().pid
                guard let address = Browser.documentURL(pid: pid) ?? Browser.currentURL(pid: pid),
                      let current = URL(string: address) else { return false }
                return current.scheme == "https" && current.host == target.host && current.path == target.path
            }
            return .url
        }
        guard let event = upcoming.first, let title = event.title, let start = event.startDate,
              let uid = event.calendarItemExternalIdentifier else {
            throw PIMFailure("no_event", "I couldn’t find an upcoming meeting.")
        }
        try await script("""
        \(localDate(start))
        set calendarsFound to every calendar whose name is arg0
        if (count calendarsFound) is not 1 then return false
        set chosenCalendar to item 1 of calendarsFound
        set hits to every event of chosenCalendar whose uid is arg1
        if (count hits) is not 1 then return false
        set chosenEvent to item 1 of hits
        if summary of chosenEvent is not arg2 then return false
        show chosenEvent
        view calendar at chosenDate
        return frontmost
        """, [event.calendar.title, uid, title])
        try await verify("event_visible") {
            guard let pid = try? front(), let window = AX.focusedWindow(AX.app(pid)) else { return false }
            return AX.find(in: window, maxNodes: 350) { el, _ in
                [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].contains { AX.string(el, $0)?.contains(title) == true }
            } != nil
        }
        return .fieldValue
    }

    private static func meetingLink(_ event: EKEvent) -> URL? {
        let text = [event.url?.absoluteString, event.location, event.notes].compactMap { $0 }.joined(separator: "\n")
        let range = NSRange(text.startIndex..., in: text)
        let links = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        return links?.matches(in: text, range: range).compactMap(\.url).first(where: conferenceURL)
    }

    static func conferenceURL(_ url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host?.lowercased(), url.user == nil, url.password == nil,
              url.port == nil || url.port == 443 else { return false }
        switch host {
        case "meet.google.com": return url.path.range(of: #"^/[a-z]{3}-[a-z]{4}-[a-z]{3}/?$"#, options: .regularExpression) != nil
        case "teams.microsoft.com", "teams.live.com": return url.path.hasPrefix("/l/meetup-join/") || url.path.hasPrefix("/meet/")
        default:
            guard host == "zoom.us" || host.hasSuffix(".zoom.us") else { return false }
            return url.path.range(of: #"^/(?:j/\d+|my/[A-Za-z0-9.]+)/?$"#, options: .regularExpression) != nil
        }
    }
}
