import AppKit
import IOKit.ps
import JevCore

extension SystemTask {
    func system(_ flow: SystemWorkflow, expecting expected: SystemWorkflow? = nil) async throws -> String {
        let failure = SystemFailure("readback", "The system setting couldn’t be verified.")
        switch flow {
        case .volume, .adjust, .mute, .dark:
            let script: String
            let read: String
            switch flow {
            case .mute(let state):
                read = "set priorValue to output muted of (get volume settings)"
                script = """
                set volume \(state == .off ? "with" : "without") output muted
                set checkedValue to (output muted of (get volume settings)) is \(state == .off)
                """
            case .dark(let state):
                read = "tell application \"System Events\" to tell appearance preferences to set priorValue to dark mode"
                await BrowserAutomation.startSystemEvents()
                let target = NSAppleEventDescriptor(bundleIdentifier: BrowserAutomation.systemEvents)
                guard AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, false) == noErr else {
                    throw SystemFailure("automation", "Allow System Events in SpaceWalk’s Automation settings for dark mode.")
                }
                script = """
                tell application "System Events" to tell appearance preferences
                    set dark mode to \(state == .on)
                    set checkedValue to (dark mode) is \(state == .on)
                end tell
                """
            default:
                read = "set priorValue to output volume of (get volume settings)"
                let level: String
                if case .volume(let percent) = flow { level = String(percent) }
                else { level = "(output volume of (get volume settings)) " + (flow == .adjust(.up) ? "+ 6" : "- 6") }
                script = """
                set levelWanted to \(level)
                if levelWanted > 100 then set levelWanted to 100
                if levelWanted < 0 then set levelWanted to 0
                set volume output volume levelWanted
                set checkedValue to (output volume of (get volume settings)) is levelWanted
                """
            }
            // Read and compare in the same process as the write. No user strings enter the script.
            let guardLine: String
            switch expected {
            case .volume(let n): guardLine = "if priorValue is not \(n) then return \"changed\""
            case .mute(let s): guardLine = "if priorValue is not \(s == .off) then return \"changed\""
            case .dark(let s): guardLine = "if priorValue is not \(s == .on) then return \"changed\""
            default: guardLine = ""
            }
            let source = """
            with timeout of 2 seconds
                \(read)
                \(guardLine)
                \(script)
                if checkedValue then return priorValue as text
                return "failed"
            end timeout
            """
            let old = try await run("/usr/bin/osascript", ["-e", source])
            switch flow {
            case .mute where Bool(old) != nil: SettingChange.current?.record(.mute(old == "true" ? .off : .on), flow)
            case .dark where Bool(old) != nil: SettingChange.current?.record(.dark(old == "true" ? .on : .off), flow)
            case .volume, .adjust:
                guard let n = Int(old) else { throw failure }
                let next = flow == .adjust(.up) ? min(100, n + 6) : max(0, n - 6)
                if case .volume = flow { SettingChange.current?.record(.volume(n), flow) }
                else { SettingChange.current?.record(.volume(n), .volume(next)) }
            default: throw failure
            }
        case .battery:
            guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
                  let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { throw failure }
            for item in list {
                guard let d = IOPSGetPowerSourceDescription(info, item)?.takeUnretainedValue() as? [String: Any],
                      d[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                      let capacity = d[kIOPSCurrentCapacityKey] as? Int, let max = d[kIOPSMaxCapacityKey] as? Int,
                      max > 0, (0...max).contains(capacity) else { continue }
                return "Battery at \(100 * capacity / max)%."
            }
            throw SystemFailure("battery", "No internal battery was available.")
        case .lock:
            func locked() -> Bool {
                (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true
            }
            if !locked() { try key(.character("q"), [.control, .command]) }
            try await wait("lock", "I couldn’t verify screen lock.", until: locked)
        case .sleep:
            // No further input after the power manager accepts the sleep request.
            _ = try await run("/usr/bin/pmset", ["sleepnow"])
        case .timed(let name, let seconds):
            // An installed, noninteractive Shortcuts action must return the active name and actual expiry.
            let expiry = Int(Date().timeIntervalSince1970) + seconds
            let input = try JSONEncoder().encode(["focus": name, "until": String(expiry)])
            let output = try await run("/usr/bin/shortcuts", ["run", "SpaceWalk Set Timed Focus", "--input-path", "-", "--output-path", "-", "--output-type", "public.plain-text"],
                                       input: String(decoding: input, as: UTF8.self))
            guard let result = try? JSONDecoder().decode([String: String].self, from: Data(output.utf8)),
                  result["focus"]?.caseInsensitiveCompare(name) == .orderedSame, result["until"] == String(expiry) else { throw failure }
        case .wifi, .bluetooth, .brightness, .focus, .audio:
            try await controlCenter(flow, expecting: expected)
        default: throw failure
        }
        return "Done."
    }

    private func controlCenter(_ flow: SystemWorkflow, expecting expected: SystemWorkflow?) async throws {
        let failure = SystemFailure("control_center", "I couldn’t verify that control in Control Center.")
        guard let running = Apps.running(bundleId: "com.apple.controlcenter") else { throw failure }
        let pid = running.processIdentifier
        guard let bar = AX.element(AX.app(pid), "AXExtrasMenuBar"),
              let toggle = AX.children(bar).first(where: { label($0).hasPrefix("Control Center") }) else { throw failure }
        func find(_ match: (AXUIElement, String) -> Bool) -> AXUIElement? {
            for window in windows(pid) {
                if let element = AX.find(in: window, where: match) { return element }
            }
            return nil
        }
        func norm(_ value: String) -> String {
            value.lowercased().replacingOccurrences(of: "‑", with: "-").replacingOccurrences(of: " focus", with: "")
        }
        func control(_ name: String) -> AXUIElement? {
            find { element, role in
                guard [kAXCheckBoxRole, kAXButtonRole, kAXRadioButtonRole, "AXSwitch", kAXSliderRole].contains(role) else { return false }
                let text = norm(label(element))
                return text == norm(name) || text.hasPrefix(norm(name) + ",")
            }
        }
        try press(toggle, pid: app.pid)
        defer { if enabled(), !Task.isCancelled, !windows(pid).isEmpty { AX.press(toggle) } }
        try await wait("panel", failure.detail) { !windows(pid).isEmpty }
        if case .brightness(let percent) = flow {
            guard let slider = find({ el, role in
                role == kAXSliderRole && ["display", "brightness"].contains(where: { norm(label(el)).contains($0) })
            }),
                  let minimum = AX.attr(slider, kAXMinValueAttribute) as? Double,
                  let maximum = AX.attr(slider, kAXMaxValueAttribute) as? Double, maximum > minimum else { throw failure }
            guard let prior = AX.attr(slider, kAXValueAttribute) as? Double,
                  minimum.isFinite, maximum.isFinite, prior.isFinite, (minimum...maximum).contains(prior) else { throw failure }
            let previous = SystemWorkflow.brightness(Int(((prior - minimum) * 100 / (maximum - minimum)).rounded()))
            guard expected == nil || expected == previous else { throw failure }
            let target = minimum + (maximum - minimum) * Double(percent) / 100
            try check()
            guard AXUIElementSetAttributeValue(slider, kAXValueAttribute as CFString, NSNumber(value: target)) == .success else { throw failure }
            try await wait("brightness", failure.detail) {
                guard let value = AX.attr(slider, kAXValueAttribute) as? Double else { return false }
                return abs(value - target) <= (maximum - minimum) * 0.01
            }
            SettingChange.current?.record(previous, flow)
            return
        }
        let name: String, desired: Bool
        switch flow {
        case .wifi(let state): name = "Wi-Fi"; desired = state == .on
        case .bluetooth(let state): name = "Bluetooth"; desired = state == .on
        case .focus(let focus, let state): name = focus; desired = state == .on
        case .audio(let device): name = device; desired = true
        default: throw failure
        }
        if control(name) == nil || flow.id == "sys.audio" {
            let module = flow.id == "sys.audio" ? "Sound" : flow.id == "sys.focus" ? "Focus" : name
            guard let button = control(module) else { throw failure }
            try check()
            if let action = AX.actions(button).first(where: { $0.contains("ShowDetail") || $0 == kAXShowMenuAction }) {
                guard AXUIElementPerformAction(button, action as CFString) == .success else { throw failure }
            } else if AX.string(button, kAXRoleAttribute) == kAXButtonRole { try press(button) }
            else { throw failure }
            try await wait("module", failure.detail) { control(name) != nil }
        }
        guard let item = control(name) else { throw failure }
        func state() -> Bool? { AX.bool(item, kAXValueAttribute) ?? AX.bool(item, kAXSelectedAttribute) }
        guard let before = state() else { throw failure }
        let prior: SystemWorkflow?
        let stateBefore: SystemWorkflow.State = before ? .on : .off
        switch flow {
        case .wifi: prior = .wifi(stateBefore)
        case .bluetooth: prior = .bluetooth(stateBefore)
        case .focus: prior = .focus(name, stateBefore)
        case .audio:
            // Only a unique, selected peer in this output list identifies the prior device.
            let peers = AX.element(item, kAXParentAttribute).map(AX.children) ?? []
            let selected = peers.filter {
                AX.string($0, kAXRoleAttribute) == AX.string(item, kAXRoleAttribute)
                    && (AX.bool($0, kAXValueAttribute) ?? AX.bool($0, kAXSelectedAttribute)) == true
            }
            if selected.count == 1, let peer = selected.first,
               let title = label(peer).split(separator: ",").first, control(String(title)) == peer {
                prior = .audio(String(title))
            } else { prior = nil }
        default: prior = nil
        }
        guard expected == nil || prior == expected else { throw failure }
        if before != desired { try press(item) }
        try await wait("switch", failure.detail) { state() == desired }
        if let prior { SettingChange.current?.record(prior, flow) }
    }
}
