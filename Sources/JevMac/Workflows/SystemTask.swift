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
            if binding == 79 || binding == 81, entry["enabled"] as? Bool != true {
                throw SystemFailure("shortcut", "Enable Move left or right a space in Keyboard Shortcuts under Mission Control.")
            }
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
        case .previousApp:
            let target = await RecentApps.activatePrevious(from: app.pid)
            // For the first switch after launch only, macOS knows the prior app.
            if target == nil { try key(.named(.tab), [.command]) }
            try await wait("previous_app", "Couldn’t verify the app switch.") {
                let front = Apps.frontmost()
                return front.pid > 0 && front.pid != app.pid && front.bundleId != Config.lockScreenBundleId
                    && (target == nil || target == front.pid)
            }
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

@MainActor
enum RecentApps {
    // Keep only live process references. SpaceWalk's own panel never counts as a switch.
    private static var recent: [NSRunningApplication] = []

    static func record(_ app: NSRunningApplication?) {
        guard let app, app.activationPolicy == .regular, app.processIdentifier != getpid(),
              app.bundleIdentifier != Config.lockScreenBundleId else { return }
        recent.removeAll { $0.isTerminated || $0.processIdentifier == app.processIdentifier }
        recent.insert(app, at: 0)
        recent = Array(recent.prefix(2))
    }

    static func activatePrevious(from pid: pid_t) -> pid_t? {
        guard !Task.isCancelled, Apps.frontmost().pid == pid, !Apps.keyboardIsOurs,
              let prior = recent.first(where: { !$0.isTerminated && $0.processIdentifier != pid }) else { return nil }
        _ = prior.activate(options: [])
        return prior.processIdentifier
    }
}
