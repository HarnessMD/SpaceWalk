import Foundation

/// The catalog uses the sound state for sys.mute (off means muted) and seconds for duration.
public enum SystemWorkflow: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable { case on, off }
    public enum Side: String, Codable, Sendable { case left, right }
    public enum Direction: String, Codable, Sendable { case up, down }

    case volume(Int)
    case adjust(Direction)
    case mute(State)
    case brightness(Int)
    case focus(String, State)
    case timed(String, Int)
    case wifi(State)
    case bluetooth(State)
    case audio(String)
    case dark(State)
    case battery
    case previousApp
    case lock
    case sleep
    case hide
    case window(String)
    case close
    case minimize
    case restore(String)
    case full
    case exit
    case tile(Side)
    case center
    case mission
    case space(Side)
    case spotlight
    case query(String)
    case convert(Double, String, String)
    case kind(String, String)
    case screen
    case copyScreen
    case area
    case captureWindow(String)
    case options
    case record
    case stop
    case cut
    case plain
    case channel(String)
    case dm(String)
    case search(String)
    case pane(String)
    case privacy(String)
    case shortcuts
    case storage
    case updates
    case login

    private var descriptor: (id: String, slots: [String: String], label: String) {
        switch self {
        case .volume(let percent): ("sys.volume", ["percent": String(percent)], "Set volume")
        case .adjust(let direction): ("sys.adjust", ["direction": direction.rawValue], "Adjust volume")
        case .mute(let state): ("sys.mute", ["state": state.rawValue], "Set sound")
        case .brightness(let percent): ("sys.brightness", ["percent": String(percent)], "Set display brightness")
        case .focus(let focus, let state): ("sys.focus", ["focus": focus, "state": state.rawValue], "Set Focus")
        case .timed(let focus, let duration): ("sys.timed", ["focus": focus, "duration": String(duration)], "Set timed Focus")
        case .wifi(let state): ("sys.wifi", ["state": state.rawValue], "Set Wi-Fi")
        case .bluetooth(let state): ("sys.bluetooth", ["state": state.rawValue], "Set Bluetooth")
        case .audio(let device): ("sys.audio", ["device": device], "Switch sound output")
        case .dark(let state): ("sys.dark", ["state": state.rawValue], "Set appearance")
        case .battery: ("sys.battery", [:], "Check battery")
        case .previousApp: ("app.previous", [:], "Switch to the previous app")
        case .lock: ("sys.lock", [:], "Lock screen")
        case .sleep: ("sys.sleep", [:], "Sleep Mac")
        case .hide: ("app.hide", [:], "Hide this app")
        case .window(let title): ("app.window", ["title": title], "Switch windows")
        case .close: ("app.close", [:], "Close window")
        case .minimize: ("app.minimize", [:], "Minimize window")
        case .restore(let title): ("app.restore", ["title": title], "Restore window")
        case .full: ("app.full", [:], "Enter full screen")
        case .exit: ("app.exit", [:], "Leave full screen")
        case .tile(let side): ("app.tile", ["side": side.rawValue], "Tile window")
        case .center: ("app.center", [:], "Center window")
        case .mission: ("app.mission", [:], "Show Mission Control")
        case .space(let direction): ("app.space", ["direction": direction.rawValue], "Switch desktops")
        case .spotlight: ("spot.open", [:], "Open Spotlight")
        case .query(let query): ("spot.query", ["query": query], "Search Spotlight")
        case .convert(let amount, let unit, let targetUnit): ("spot.convert", ["amount": String(amount), "unit": unit, "targetUnit": targetUnit], "Convert in Spotlight")
        case .kind(let kind, let date): ("spot.kind", ["kind": kind, "date": date], "Find files in Spotlight")
        case .screen: ("capture.screen", [:], "Take screenshot")
        case .copyScreen: ("capture.copy", [:], "Copy screenshot")
        case .area: ("capture.area", [:], "Start screenshot selection")
        case .captureWindow(let title): ("capture.window", ["title": title], "Capture window")
        case .options: ("capture.options", [:], "Show screenshot controls")
        case .record: ("capture.record", [:], "Start screen recording")
        case .stop: ("capture.stop", [:], "Stop screen recording")
        case .cut: ("edit.cut", [:], "Cut selection")
        case .plain: ("edit.plain", [:], "Paste without formatting")
        case .channel(let channel): ("slack.channel", ["channel": channel], "Open Slack channel")
        case .dm(let person): ("slack.dm", ["person": person], "Open Slack conversation")
        case .search(let query): ("slack.search", ["query": query], "Search Slack")
        case .pane(let pane): ("settings.pane", ["pane": pane], "Open settings")
        case .privacy(let permission): ("settings.privacy", ["permission": permission], "Show permissions")
        case .shortcuts: ("settings.shortcuts", [:], "Show keyboard shortcuts")
        case .storage: ("settings.storage", [:], "Show storage")
        case .updates: ("settings.updates", [:], "Show Software Update")
        case .login: ("settings.login", [:], "Show login items")
        }
    }

    public var id: String { descriptor.id }
    public var slots: [String: String] { descriptor.slots }
    var label: String { descriptor.label }

    package static func settingsPane(named name: String) -> (key: String, value: String)? {
        let panes = [
            "Wi-Fi": "wifi", "Displays": "Displays-Settings", "Sound": "Sound-Settings", "Bluetooth": "BluetoothSettings",
            "General": "systempreferences.GeneralSettings", "Keyboard": "Keyboard-Settings", "Focus": "Focus-Settings",
            "Appearance": "Appearance-Settings", "Network": "Network-Settings", "Battery": "Battery-Settings",
            "Accessibility": "Accessibility-Settings", "Notifications": "Notifications-Settings", "Privacy & Security": "settings.PrivacySecurity",
            "Trackpad": "Trackpad-Settings", "Mouse": "Mouse-Settings", "Desktop & Dock": "Desktop-Settings"
        ]
        func norm(_ s: String) -> String { s.lowercased().replacingOccurrences(of: "-", with: "").replacingOccurrences(of: "‑", with: "") }
        let target = norm(name)
        return panes.first { norm($0.key) == target }
    }

    public init?(id: String, slots: [String: String]) {
        guard slots.values.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            $0.count <= 512 && $0.rangeOfCharacter(from: .controlCharacters) == nil }) else { return nil }
        switch id {
        case "sys.volume":
            guard let percent = slots["percent"].flatMap(Int.init), (0...100).contains(percent) else { return nil }
            self = .volume(percent)
        case "sys.adjust":
            guard let direction = Direction(rawValue: slots["direction"]?.lowercased() ?? "") else { return nil }
            self = .adjust(direction)
        case "sys.mute":
            guard let state = State(rawValue: slots["state"]?.lowercased() ?? "") else { return nil }
            self = .mute(state)
        case "sys.brightness":
            guard let percent = slots["percent"].flatMap(Int.init), (0...100).contains(percent) else { return nil }
            self = .brightness(percent)
        case "sys.focus":
            guard let focus = slots["focus"], let state = State(rawValue: slots["state"]?.lowercased() ?? "") else { return nil }
            self = .focus(focus, state)
        case "sys.timed":
            guard let focus = slots["focus"], let duration = slots["duration"].flatMap(Int.init), (1...86400).contains(duration) else { return nil }
            self = .timed(focus, duration)
        case "sys.wifi":
            guard let state = State(rawValue: slots["state"]?.lowercased() ?? "") else { return nil }
            self = .wifi(state)
        case "sys.bluetooth":
            guard let state = State(rawValue: slots["state"]?.lowercased() ?? "") else { return nil }
            self = .bluetooth(state)
        case "sys.audio":
            guard let device = slots["device"] else { return nil }
            self = .audio(device)
        case "sys.dark":
            guard let state = State(rawValue: slots["state"]?.lowercased() ?? "") else { return nil }
            self = .dark(state)
        case "sys.battery":
            self = .battery
        case "app.previous": self = .previousApp
        case "sys.lock":
            self = .lock
        case "sys.sleep":
            self = .sleep
        case "app.hide":
            self = .hide
        case "app.window":
            guard let title = slots["title"] else { return nil }
            self = .window(title)
        case "app.close":
            self = .close
        case "app.minimize":
            self = .minimize
        case "app.restore":
            guard let title = slots["title"] else { return nil }
            self = .restore(title)
        case "app.full":
            self = .full
        case "app.exit":
            self = .exit
        case "app.tile":
            guard let side = Side(rawValue: slots["side"]?.lowercased() ?? "") else { return nil }
            self = .tile(side)
        case "app.center":
            self = .center
        case "app.mission":
            self = .mission
        case "app.space":
            guard let direction = Side(rawValue: slots["direction"]?.lowercased() ?? "") else { return nil }
            self = .space(direction)
        case "spot.open":
            self = .spotlight
        case "spot.query":
            guard let query = slots["query"] else { return nil }
            self = .query(query)
        case "spot.convert":
            guard let amount = slots["amount"].flatMap(Double.init), amount.isFinite, let unit = slots["unit"], let targetUnit = slots["targetUnit"] else { return nil }
            self = .convert(amount, unit, targetUnit)
        case "spot.kind":
            guard let kind = slots["kind"], let date = slots["date"] else { return nil }
            self = .kind(kind, date)
        case "capture.screen":
            self = .screen
        case "capture.copy":
            self = .copyScreen
        case "capture.area":
            self = .area
        case "capture.window":
            guard let title = slots["title"] else { return nil }
            self = .captureWindow(title)
        case "capture.options":
            self = .options
        case "capture.record":
            self = .record
        case "capture.stop":
            self = .stop
        case "edit.cut":
            self = .cut
        case "edit.plain":
            self = .plain
        case "slack.channel":
            guard let channel = slots["channel"] else { return nil }
            self = .channel(channel)
        case "slack.dm":
            guard let person = slots["person"] else { return nil }
            self = .dm(person)
        case "slack.search":
            guard let query = slots["query"] else { return nil }
            self = .search(query)
        case "settings.pane":
            guard let pane = slots["pane"], Self.settingsPane(named: pane) != nil else { return nil }
            self = .pane(pane)
        case "settings.privacy":
            guard let permission = slots["permission"] else { return nil }
            self = .privacy(permission)
        case "settings.shortcuts":
            self = .shortcuts
        case "settings.storage":
            self = .storage
        case "settings.updates":
            self = .updates
        case "settings.login":
            self = .login
        default: return nil
        }
        guard slots.keys == self.slots.keys else { return nil }
    }

    public func candidate(on screen: Observation) -> Candidate {
        Candidate(id: id, snapshotId: screen.snapshotId, action: .systemWorkflow(self), expectedPostcondition: label)
    }
}

public struct SystemRegistry: Sendable {
    public init() {}

    public func candidate(id: String, slots: [String: String], on screen: Observation) -> Candidate? {
        guard !screen.unavailable, id == "sys.lock" || (!screen.blackedOut && !screen.unreadable),
              screen.app.bundleId != Config.lockScreenBundleId else { return nil }
        return SystemWorkflow(id: id, slots: slots)?.candidate(on: screen)
    }
}
