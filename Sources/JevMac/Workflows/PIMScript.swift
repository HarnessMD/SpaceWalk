import AppKit
import JevCore

extension PIMTask {
    /// Only fixed application IDs and scripts are used. Pass literal values as quoted
    /// data on standard input, never through a shell, command line, or request log.
    func script(_ program: String, _ values: [String] = []) async throws {
        _ = try front()
        let target = NSAppleEventDescriptor(bundleIdentifier: bundle)
        guard AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, false) == noErr else {
            throw PIMFailure("automation_access", "Automation access isn’t available for this app.")
        }
        let bindings = values.enumerated().map { i, text in
            let escaped = text.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\r", with: "\\r")
                .replacingOccurrences(of: "\n", with: "\\n")
            return "set arg\(i) to \"\(escaped)\""
        }.joined(separator: "\n")
        let applications = ["com.apple.Notes": "Notes", "com.apple.reminders": "Reminders",
                            "com.apple.mail": "Mail", "com.apple.iCal": "Calendar"]
        guard let name = applications[bundle] else { throw PIMFailure("wrong_app") }
        let source = """
        \(bindings)
        with timeout of 2 seconds
            tell application "/System/Applications/\(name).app"
                if not frontmost then return false
                \(program)
            end tell
        end timeout
        """
        let data = Data(source.utf8)
        guard data.count <= 16_384 else { throw PIMFailure("too_long", "The request was too long.") }
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        _ = try front()
        let deadline = Mono.now() + 2
        try process.run()
        defer { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        try input.fileHandleForWriting.write(contentsOf: data)
        try input.fileHandleForWriting.close()
        while process.isRunning {
            try check()
            guard Mono.now() < deadline else { throw PIMFailure("timeout", "The app didn’t respond in time.") }
            try await Task.sleep(for: .milliseconds(15))
        }
        let reply = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        guard process.terminationStatus == 0, reply == "true\n" else {
            throw PIMFailure("script_unverified", "The app didn’t confirm the requested change.")
        }
    }

    /// Set day to 1 before the month so a 31st cannot overflow into the following month.
    func localDate(_ date: Date) -> String {
        let calendar = Calendar.current
        let time = calendar.component(.hour, from: date) * 3600 + calendar.component(.minute, from: date) * 60
            + calendar.component(.second, from: date)
        return """
        set chosenDate to current date
        set day of chosenDate to 1
        set year of chosenDate to \(calendar.component(.year, from: date))
        set month of chosenDate to \(calendar.component(.month, from: date))
        set day of chosenDate to \(calendar.component(.day, from: date))
        set time of chosenDate to \(time)
        """
    }

    func reminder(_ text: String, due: Date?, list: String?) async throws {
        let target = list == nil ? "set chosenList to default list" : """
        set matchesFound to every list whose name is arg1
        if (count matchesFound) is not 1 then return false
        set chosenList to item 1 of matchesFound
        """
        let dates = due == nil ? "" : ", due date:chosenDate, remind me date:chosenDate"
        let verifyDates = due == nil ? "" : """
        if (due date of createdItem) is not chosenDate then return false
        if (remind me date of createdItem) is not chosenDate then return false
        """
        try await script("""
        \(target)
        \(due.map(localDate) ?? "")
        set createdItem to make new reminder at end of reminders of chosenList with properties {name:arg0\(dates)}
        \(verifyDates)
        return (id of createdItem is not missing value and name of createdItem is arg0 and id of container of createdItem is id of chosenList)
        """, [text, list ?? ""])
    }

    func notes() async throws {
        switch workflow {
        case .newNote(let value), .capture(let value):
            let html = value.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
                .replacingOccurrences(of: "\n", with: "<br>")
            try await script("""
            set destFolder to default folder of default account
            set chosenNote to make new note at destFolder with properties {body:arg0}
            show chosenNote
            set actualText to plaintext of chosenNote
            considering case
                return ((actualText is arg1 or actualText is (arg1 & linefeed)) and id of item 1 of (get selection) is id of chosenNote)
            end considering
            """, ["<div>\(html)</div>", value])
        case .openNote(let title), .append(let title, _):
            try await script("""
            set hits to every note whose name is arg0 and password protected is false
            if (count hits) is not 1 then return false
            set chosenNote to item 1 of hits
            show chosenNote
            return (id of item 1 of (get selection) is id of chosenNote)
            """, [title])
            if case .append(_, let text) = workflow { try await append(text, to: title) }
        default: throw PIMFailure("wrong_action")
        }
    }

    /// Append through the selection so the existing rich content and attachments are untouched.
    private func append(_ text: String, to title: String) async throws {
        let pid = try front()
        func editor() -> AXUIElement? {
            guard (try? front()) == pid, let window = AX.focusedWindow(AX.app(pid)) else { return nil }
            return AX.find(in: window, maxNodes: 250) { el, role in
                guard role == kAXTextAreaRole, let value = AX.string(el, kAXValueAttribute) else { return false }
                return value.split(whereSeparator: \.isNewline).first?.caseInsensitiveCompare(title) == .orderedSame
            }
        }
        try await verify("note_editor") { editor() != nil }
        guard let el = editor(), let before = AX.string(el, kAXValueAttribute) else { throw PIMFailure("note_missing") }
        let suffix = (before.hasSuffix("\n") ? "" : "\n") + text
        var range = CFRange(location: before.utf16.count, length: 0)
        guard let end = AXValueCreate(.cfRange, &range),
              AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success,
              AXUIElementSetAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, end) == .success,
              (try? front()) == pid, AX.string(el, kAXValueAttribute) == before,
              AXUIElementSetAttributeValue(el, kAXSelectedTextAttribute as CFString, suffix as CFString) == .success else {
            throw PIMFailure("note_append", "I couldn’t append to this note.")
        }
        try await verify("note_text") { AX.string(el, kAXValueAttribute) == before + suffix }
    }
}
