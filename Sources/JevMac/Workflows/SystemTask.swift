import AppKit
import JevCore

struct SystemFailure: Error {
    let token: String
    let detail: String
    init(_ token: String, _ detail: String) { self.token = token; self.detail = detail }
}

/// One dispatch. Poll only readback, never the action.
struct SystemTask {
    let app: AppIdentity
    let enabled: @Sendable () -> Bool

    func check(_ pid: pid_t? = nil) throws {
        try Task.checkCancellation()
        guard enabled(), !Apps.keyboardIsOurs, pid == nil || Apps.frontmost().pid == pid else {
            throw SystemFailure("focus_changed", "The active app changed.")
        }
    }

    func wait(_ token: String, _ detail: String, seconds: Double = 1.5, until read: () -> Bool) async throws {
        let end = Mono.now() + seconds
        repeat {
            try Task.checkCancellation()
            if read() { return }
            try await Task.sleep(for: .milliseconds(50))
        } while Mono.now() < end
        throw SystemFailure(token, detail)
    }

    func key(_ key: Key, _ flags: Modifiers, pid: pid_t? = nil, binding: Int? = nil) throws {
        var key = key, flags = flags
        if let binding, let shortcuts = UserDefaults.standard.persistentDomain(forName: "com.apple.symbolichotkeys")?["AppleSymbolicHotKeys"] as? [String: Any],
           let entry = shortcuts[String(binding)] as? [String: Any] {
            guard entry["enabled"] as? Bool == true, let value = entry["value"] as? [String: Any],
                  let keys = value["parameters"] as? [Int], keys.count == 3,
                  let code = CGKeyCode(exactly: keys[1]), let bound = CGEventFactory.key(for: code),
                  let mask = UInt64(exactly: keys[2]) else {
                throw SystemFailure("shortcut", "That keyboard shortcut is unavailable.")
            }
            key = bound
            flags = CGEventFactory.modifiers(CGEventFlags(rawValue: mask))
        }
        let down = try CGEventFactory.make(.keyDown(key, modifiers: flags))
        let up = try CGEventFactory.make(.keyUp(key, modifiers: flags))
        try check(pid ?? app.pid)
        if let pid { down.postToPid(pid); up.postToPid(pid) }
        else { down.post(tap: .cghidEventTap); up.post(tap: .cghidEventTap) }
    }

    func run(_ path: String, _ args: [String], input: String? = nil) async throws -> String {
        try check()
        let process = Process(), output = Pipe(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        process.standardInput = pipe
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        if let input { try pipe.fileHandleForWriting.write(contentsOf: Data(input.utf8)) }
        try pipe.fileHandleForWriting.close()
        try await wait("timeout", "The system command timed out.", seconds: 1.9) { !process.isRunning }
        guard process.terminationStatus == 0 else { throw SystemFailure("command", "The system command failed.") }
        return String(decoding: output.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func perform(_ flow: SystemWorkflow) async throws -> String {
        try check(app.pid)
        guard SystemWorkflow(id: flow.id, slots: flow.slots) == flow else {
            throw SystemFailure("slots", "The command was incomplete.")
        }
        switch flow {
        case .volume, .adjust, .mute, .dark, .sleep, .lock, .battery, .focus, .timed, .brightness, .wifi, .bluetooth, .audio:
            return try await system(flow)
        case .window, .hide, .tile, .center, .close, .restore, .full, .exit, .minimize, .mission, .space:
            try await window(flow)
        case .screen, .copyScreen, .area, .captureWindow, .options, .record, .stop:
            try await capture(flow)
        case .cut, .plain:
            try await clipboard(flow)
        case .channel, .search, .dm:
            try await slack(flow)
        case .spotlight, .query, .convert, .kind:
            try await spotlight(flow)
        case .pane, .privacy, .shortcuts, .storage, .updates, .login:
            try await settings(flow)
        }
        return "Done."
    }

    func label(_ element: AXUIElement) -> String {
        for attr in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] {
            if let text = AX.string(element, attr), !text.isEmpty { return text }
        }
        return ""
    }

    func windows(_ pid: pid_t) -> [AXUIElement] {
        AX.attr(AX.app(pid), kAXWindowsAttribute) as? [AXUIElement] ?? []
    }

    func press(_ element: AXUIElement?, pid: pid_t? = nil) throws {
        try check(pid)
        guard let element, AX.bool(element, kAXEnabledAttribute) != false, AX.press(element) else {
            throw SystemFailure("control", "The requested control was unavailable.")
        }
    }
}
