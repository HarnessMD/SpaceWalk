import Foundation

/// Turns a slot's words into the value a workflow takes. Text slots keep the user's words as said. Typed
/// slots get a canonical value (an ordinal as digits, a date in the local time zone) or nil when the words
/// are not one, so a rule that caught the wrong words does not match.
public struct SlotResolver: Sendable {
    public var now: Date
    public var calendar: Calendar
    public var apps: [Config.AppEntry]

    public init(now: Date = Date(), timeZone: TimeZone = .current, apps: [Config.AppEntry] = []) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        calendar.locale = Locale(identifier: "en_US_POSIX")
        self.now = now; self.calendar = calendar; self.apps = apps
    }

    // Optional words can backtrack into a capture ("google search for" → "for").
    // Inspect the words without stripping anything from a real value.
    static func hasContent(_ value: String, query: Bool = false) -> Bool {
        StepCandidates.tokens(value).contains { word in
            !["uh", "um", "er", "erm", "please", "for", "the", "a", "an", "to", "on", "in"].contains(word)
                && !(query && word == "search")
        }
    }

    /// `said` is the original words, `norm` their normalized tokens.
    public func resolve(type: String, name: String, said: String, norm: [String]) -> String? {
        if ["query", "text", "track"].contains(name),
           !Self.hasContent(said, query: name == "query") { return nil }
        switch type {
        case "ordinal", "ordinal-or-last": return Self.ordinal(norm).map { $0 < 0 ? "last" : String($0) }
        case "number": return Self.number(norm).map(Self.format)
        case "percent": return Self.percent(norm).map(Self.format)
        case "duration": return Self.duration(norm).map { String(Int($0)) }
        case "date": return date(norm).map(isoDate)
        case "datetime": return datetime(norm).map(isoDateTime)
        case "hostname": return Self.hostname(said)
        case "app-name":
            let target = StepCandidates.tokens(said)
            let found = StepCandidates.namedApps(target, in: Config.apps + apps)
            guard let app = found.first, found.allSatisfy({ $0.bundleId.lowercased() == app.bundleId.lowercased() }) else { return nil }
            return app.name
        case "enum": return Self.enumValue(name, norm)
        case "literal-text", "description", "URL-reference": return said.isEmpty ? nil : said
        default:
            // A name: "Maya's channel" names Maya.
            var value = said
            for suffix in ["'s", "\u{2019}s"] where value.lowercased().hasSuffix(suffix) && value.count > 2 { value.removeLast(2) }
            return value.isEmpty ? nil : value
        }
    }

    // MARK: Numbers

    static let units: [String: Double] = [
        "zero": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9,
        "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15, "sixteen": 16,
        "seventeen": 17, "eighteen": 18, "nineteen": 19, "a": 1, "an": 1,
    ]
    static let tens: [String: Double] = ["twenty": 20, "thirty": 30, "forty": 40, "fifty": 50, "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90]
    static let ordinals: [String: Int] = [
        "first": 1, "second": 2, "third": 3, "fourth": 4, "fifth": 5, "sixth": 6, "seventh": 7, "eighth": 8, "ninth": 9,
        "tenth": 10, "eleventh": 11, "twelfth": 12, "last": -1,
    ]

    /// "forty two", "42", "one hundred", "half", "one and a half", "point seven five".
    static func number(_ w: [String]) -> Double? {
        var words = w.filter { $0 != "and" }
        guard !words.isEmpty else { return nil }
        if words == ["half"] || words == ["a", "half"] { return 0.5 }
        if words == ["double"] { return 2 }
        if words.count == 1, let d = Double(words[0]) { return d }
        var fraction = 0.0
        if let p = words.firstIndex(of: "point") {
            let digits = words[(p + 1)...].compactMap { units[$0].map { Int($0) } ?? Int($0) }
            guard digits.count == words.count - p - 1, !digits.isEmpty else { return nil }
            fraction = Double("0." + digits.map(String.init).joined()) ?? 0
            words = Array(words[..<p])
            if words.isEmpty { return fraction }
        }
        if words.last == "half" { fraction += 0.5; words.removeLast(); if words.last == "a" { words.removeLast() } }
        var total = 0.0, current = 0.0
        for word in words {
            if let u = units[word] { current += u }
            else if let t = tens[word] { current += t }
            else if word == "hundred" { current = max(current, 1) * 100 }
            else if word == "thousand" { total += max(current, 1) * 1000; current = 0 }
            else if let d = Double(word) { current += d }
            else { return nil }
        }
        return total + current + fraction
    }

    static func format(_ d: Double) -> String { d == d.rounded() ? String(Int(d)) : String(d) }

    /// "second", "2nd", "two", "number nine", "last". -1 means the last.
    static func ordinal(_ w: [String]) -> Int? {
        var words = w.filter { !["the", "number", "no"].contains($0) }
        if words.count > 1, ["one", "option", "item", "result", "link", "tab"].contains(words.last!) { words.removeLast() }
        guard !words.isEmpty else { return nil }
        if words.count == 1, let o = ordinals[words[0]] { return o }
        if words.count == 1, let n = Int(words[0].trimmingCharacters(in: .letters)), n > 0,
           words[0].hasSuffix("st") || words[0].hasSuffix("nd") || words[0].hasSuffix("rd") || words[0].hasSuffix("th") || Int(words[0]) != nil { return n }
        guard let n = number(words), n >= 1, n == n.rounded(), !words.contains("a"), !words.contains("an") else { return nil }
        return Int(n)
    }

    static func percent(_ w: [String]) -> Double? {
        var words = w.filter { !["percent", "per", "cent", "%"].contains($0) }
        if words.last == "volume" || words.last == "brightness" { words.removeLast() }
        if words == ["half"] { return 50 }
        if words == ["full"] || words == ["max"] || words == ["maximum"] { return 100 }
        guard let n = number(words), n >= 0, n <= 100 else { return nil }
        return n
    }

    /// Seconds. "ten minutes", "an hour", "half an hour", "twenty five minute", "90 seconds".
    static func duration(_ w: [String]) -> Double? {
        var words = w.filter { $0 != "for" }
        if words.starts(with: ["half", "an"]) || words.starts(with: ["half", "a"]) { words.removeFirst(2); words.insert(contentsOf: ["a", "half"], at: 0) }
        guard let unitWord = words.last else { return nil }
        let unit: Double
        switch unitWord {
        case "second", "seconds", "sec", "secs": unit = 1
        case "minute", "minutes", "min", "mins": unit = 60
        case "hour", "hours", "hr", "hrs": unit = 3600
        default: return nil
        }
        words.removeLast()
        if words.isEmpty || words == ["a"] || words == ["an"] { return unit }
        if words == ["a", "half"] || words == ["half", "a"] || words == ["half"] { return unit / 2 }
        guard let n = number(words), n > 0 else { return nil }
        return n * unit
    }

    static func hostname(_ said: String) -> String? {
        var s = said.lowercased().replacingOccurrences(of: " dot ", with: ".")
        s = s.replacingOccurrences(of: " ", with: "").trimmingCharacters(in: CharacterSet(charactersIn: ".,?!"))
        if s.hasPrefix("www.") { s.removeFirst(4) }
        let parts = s.split(separator: ".")
        guard parts.count >= 2, let tld = parts.last, (2...6).contains(tld.count), tld.allSatisfy(\.isLetter),
              parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" } }) else { return nil }
        return s
    }

    static let enumWords: [String: String] = [
        "up": "up", "down": "down", "left": "left", "right": "right", "top": "top", "bottom": "bottom",
        "next": "next", "previous": "previous", "prev": "previous", "forward": "forward", "ahead": "forward", "back": "back",
        "in": "in", "out": "out", "on": "on", "off": "off", "enable": "on", "disable": "off",
        "driving": "driving", "walking": "walking", "transit": "transit",
        "day": "day", "week": "week", "month": "month", "year": "year",
    ]
    static func enumValue(_ name: String, _ w: [String]) -> String? {
        let values = Set(w.compactMap { enumWords[$0] })
        return values.count == 1 ? values.first : nil
    }

    // MARK: Dates, in the local time zone

    static let weekdays = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"]
    static let months = ["january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december"]

    func isoDate(_ d: Date) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: d)
        return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
    }

    func isoDateTime(_ d: Date) -> String {
        let f = ISO8601DateFormatter()
        f.timeZone = calendar.timeZone
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: d)
    }

    /// The day the words name, or nil. "today", "tomorrow", "friday", "next friday", "may tenth", "june first".
    func date(_ w: [String]) -> Date? {
        let words = w.filter { !["on", "the", "for", "of", "this", "coming"].contains($0) }
        guard !words.isEmpty else { return nil }
        let today = calendar.startOfDay(for: now)
        func add(_ days: Int) -> Date { calendar.date(byAdding: .day, value: days, to: today)! }
        switch words {
        case ["today"], ["tonight"]: return today
        case ["tomorrow"]: return add(1)
        case ["yesterday"]: return add(-1)
        case ["day", "after", "tomorrow"]: return add(2)
        default: break
        }
        var rest = words[...]
        var shift = 0
        if rest.first == "next" { shift = 7; rest = rest.dropFirst() }
        if rest.first == "last" { shift = -7; rest = rest.dropFirst() }
        if rest.count == 1, let wd = Self.weekdays.firstIndex(of: rest.first!) {
            let current = calendar.component(.weekday, from: today) - 1
            var ahead = (wd - current + 7) % 7
            if shift == -7 { ahead = ahead == 0 ? -7 : ahead - 7 } else if shift == 7 && ahead == 0 { ahead = 7 }
            return add(ahead)
        }
        // "may tenth", "tenth of may", "june 1st"
        if let m = words.firstIndex(where: { Self.months.contains($0) }) {
            let month = Self.months.firstIndex(of: words[m])! + 1
            let others = words.enumerated().filter { $0.offset != m }.map(\.element)
            guard let day = Self.ordinal(others) ?? Self.number(others).map({ Int($0) }), (1...31).contains(day) else { return nil }
            var c = calendar.dateComponents([.year], from: today)
            c.month = month; c.day = day
            guard var d = calendar.date(from: c) else { return nil }
            if d < today { d = calendar.date(byAdding: .year, value: 1, to: d)! }
            return d
        }
        return nil
    }

    /// A day and a time. "tomorrow at nine in the morning", "at noon today", "in ten minutes", "friday at ten am".
    func datetime(_ w: [String]) -> Date? {
        var words = w
        if words.first == "in", let secs = Self.duration(Array(words.dropFirst())) { return now.addingTimeInterval(secs) }
        // Pull the time of day out; what is left names the day.
        var hour: Int?, minute = 0, pm: Bool?
        if let i = words.firstIndex(where: { $0 == "noon" || $0 == "midday" }) { hour = 12; words.remove(at: i); pm = true }
        if let i = words.firstIndex(of: "midnight") { hour = 0; words.remove(at: i); pm = false }
        for (part, isPM) in [("morning", false), ("afternoon", true), ("evening", true), ("tonight", true)] {
            if let i = words.firstIndex(of: part) {
                words.remove(at: i)
                if i > 0, i - 1 < words.count, words[i - 1] == "the" { words.remove(at: i - 1) }
                if i > 1, i - 2 < words.count, words[i - 2] == "in" { words.remove(at: i - 2) }
                pm = isPM
                if part == "tonight" { words.append("today") }
            }
        }
        for (part, isPM) in [("am", false), ("a.m", false), ("pm", true), ("p.m", true)] where words.contains(part) {
            words.removeAll { $0 == part }; pm = isPM
        }
        if hour == nil, let at = words.firstIndex(where: { $0 == "at" || $0 == "from" }) {
            var j = at + 1, timeWords: [String] = []
            while j < words.count, Self.units[words[j]] != nil || Self.tens[words[j]] != nil || Int(words[j].replacingOccurrences(of: ":", with: "")) != nil || words[j] == "o'clock" || words[j] == "thirty" || words[j] == "fifteen" || words[j] == "forty" {
                if !["a", "an"].contains(words[j]) { timeWords.append(words[j]) }
                j += 1
            }
            words.removeSubrange(at..<j)
            timeWords.removeAll { $0 == "o'clock" }
            if let first = timeWords.first, first.contains(":") {
                let p = first.split(separator: ":").compactMap { Int($0) }
                guard p.count == 2 else { return nil }
                hour = p[0]; minute = p[1]
            } else if let first = timeWords.first, let h = Self.number([first]) {
                hour = Int(h)
                if timeWords.count > 1, let m = Self.number(Array(timeWords.dropFirst())) { minute = Int(m) }
            } else { return nil }
        }
        guard var h = hour, (0...23).contains(h), (0...59).contains(minute) else { return nil }
        if pm == true, h < 12 { h += 12 }
        if pm == nil, h >= 1, h <= 7 { h += 12 }   // "at three" means the afternoon
        words.removeAll { $0 == "at" || $0 == "from" }
        let day: Date
        if words.isEmpty { day = calendar.startOfDay(for: now) }
        else if let d = date(words) { day = d } else { return nil }
        var result = calendar.date(bySettingHour: h, minute: minute, second: 0, of: day)!
        if words.isEmpty, result < now { result = calendar.date(byAdding: .day, value: 1, to: result)! }
        return result
    }

    // MARK: What typed slots may contain, for the rule patterns

    static let numberWords = Array(units.keys) + Array(tens.keys) + ["hundred", "thousand", "half", "point", "and", "double"]
    /// Words a typed slot is made of; a rule's slot of that type only spans these.
    static func vocabulary(_ type: String) -> [String]? {
        let digits = #"\d+(?:st|nd|rd|th)?"#
        switch type {
        case "ordinal", "ordinal-or-last": return Array(ordinals.keys) + Array(units.keys) + Array(tens.keys) + ["number", digits]
        case "number", "percent": return numberWords + [#"\d+(?:\.\d+)?"#, "percent"]
        case "duration": return numberWords + [digits, "second", "seconds", "minute", "minutes", "hour", "hours", "mins", "hrs"]
        case "date": return weekdays + months + Array(ordinals.keys) + numberWords + [digits, "today", "tomorrow", "yesterday", "tonight", "next", "last", "this", "the", "of", "on", "day", "after", "coming"]
        case "datetime": return vocabulary("date")! + vocabulary("duration")! + ["at", "in", "from", "noon", "midday", "midnight", "morning", "afternoon", "evening", "am", "pm", "a.m", "p.m", "o'clock", #"\d+:\d+"#]
        default: return nil
        }
    }
}
