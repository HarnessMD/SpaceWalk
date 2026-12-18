import Foundation

/// A whole phrase, never a substring. Capture ranges point into the original dictation.
func pimGroups(_ value: String, _ pattern: String) -> [String]? {
    guard let regex = try? NSRegularExpression(pattern: "^(?:\(pattern))$", options: [.caseInsensitive, .dotMatchesLineSeparators]),
          let match = regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) else { return nil }
    return (1..<match.numberOfRanges).map {
        guard let range = Range(match.range(at: $0), in: value) else { return "" }
        return String(value[range])
    }
}

enum PIMTime {
    static let day = #"(?:today|tomorrow|(?:next )?(?:monday|tuesday|wednesday|thursday|friday|saturday|sunday)|\d{4}-\d\d-\d\d)"#
    static let amount = #"(?:a half|half an|half|an?|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|fifteen|twenty|thirty|forty[- ]five|sixty|ninety|\d{1,4})[ -](?:hours?|minutes?|mins?)"#
    static let clock = #"(?:noon|midnight|(?:\d{1,2}(?::\d\d)?|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve)(?:\s*[ap]\.?m\.?)?)"#
    static let period = #"(?:(?:in the )?(?:morning|afternoon|evening|night))"#
    static let when = "(?:in \(amount)|(?:on )?\(day)(?: at \(clock))?(?: \(period))?|at \(clock)(?: (?:on )?\(day))?(?: \(period))?)"

    static func number(_ s: String) -> Int? {
        if let n = Int(s) { return n }
        let small = "zero one two three four five six seven eight nine ten eleven twelve".split(separator: " ")
        return small.firstIndex(of: Substring(s)) ?? ["a": 1, "an": 1, "fifteen": 15, "twenty": 20, "thirty": 30,
            "forty-five": 45, "forty five": 45, "sixty": 60, "ninety": 90][s]
    }

    static func minutes(_ phrase: String) -> Int? {
        // The catalog router normalizes durations to seconds.
        if let seconds = Int(phrase) {
            guard (60...86_400).contains(seconds), seconds.isMultiple(of: 60) else { return nil }
            return seconds / 60
        }
        let s = phrase.lowercased()
        if ["half hour", "a half hour", "half an hour", "half-hour", "a half-hour"].contains(s) { return 30 }
        guard let g = pimGroups(s, #"(.+?)[ -](hours?|minutes?|mins?)"#), let n = number(g[0]), (1...1440).contains(n) else { return nil }
        let result = n * (g[1].hasPrefix("hour") ? 60 : 1)
        return result <= 1440 ? result : nil
    }

    static func date(_ phrase: String, now: Date, calendar: Calendar) -> Date? {
        if let date = try? Date(phrase, strategy: .iso8601) { return date }
        let s = phrase.lowercased().replacingOccurrences(of: ".", with: "")
        if s.hasPrefix("in "), let n = minutes(String(s.dropFirst(3))) {
            return calendar.date(byAdding: .minute, value: n, to: Date(timeIntervalSince1970: floor(now.timeIntervalSince1970)))
        }
        let dayWord: String, time: String, part: String
        if let g = pimGroups(s, "(?:on )?(\(day))(?: at (\(clock)))?(?: (\(period)))?") {
            (dayWord, time, part) = (g[0], g[1], g[2])
        } else if let g = pimGroups(s, "(?:at )?(\(clock))(?: (?:on )?(\(day)))?(?: (\(period)))?") {
            (dayWord, time, part) = (g[1], g[0], g[2])
        } else { return nil }

        var base = calendar.startOfDay(for: now)
        if dayWord == "tomorrow" {
            guard let d = calendar.date(byAdding: .day, value: 1, to: base) else { return nil }
            base = d
        } else if let g = pimGroups(dayWord, #"(\d{4})-(\d\d)-(\d\d)"#) {
            let target = DateComponents(year: Int(g[0]), month: Int(g[1]), day: Int(g[2]))
            guard target.isValidDate(in: calendar), let d = calendar.date(from: target) else { return nil }
            base = d
        } else if !dayWord.isEmpty, dayWord != "today" {
            let names = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"]
            guard let i = names.firstIndex(where: { dayWord.hasSuffix($0) }),
                  let d = calendar.nextDate(after: base, matching: DateComponents(weekday: i + 1), matchingPolicy: .nextTime) else { return nil }
            base = d
        }

        var hour = 9, minute = 0
        if time == "noon" { hour = 12 }
        else if time == "midnight" { hour = 0 }
        else if !time.isEmpty {
            guard let g = pimGroups(time, #"([a-z]+|\d{1,2})(?::(\d\d))?\s*(am|pm)?"#),
                  let h = number(g[0]), h < 24 else { return nil }
            hour = h
            minute = Int(g[1]) ?? 0
            if !g[2].isEmpty || !part.isEmpty {
                guard (1...12).contains(h) else { return nil }
                let pm = g[2] == "pm" || (!part.isEmpty && !part.hasSuffix("morning"))
                hour = h % 12 + (pm ? 12 : 0)
            }
        } else if part.hasSuffix("afternoon") { hour = 14 }
        else if part.hasSuffix("evening") || part.hasSuffix("night") { hour = 18 }

        // Reject nonexistent local times, including the missing hour at a daylight saving transition.
        guard minute < 60, let result = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: base, matchingPolicy: .strict),
              calendar.isDate(result, inSameDayAs: base) else { return nil }
        if dayWord.isEmpty, result <= now { return calendar.date(byAdding: .day, value: 1, to: result) }
        return result
    }
}
