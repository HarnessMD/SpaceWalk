import AppKit
import Combine
import CoreGraphics

/// The four permissions SpaceWalk can't work without, in the order they are asked for.
public enum AppPermission: String, CaseIterable, Identifiable, Sendable {
    case microphone, speech, accessibility, screenRecording
    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .microphone: "Microphone"
        case .speech: "Speech Recognition"
        case .accessibility: "Accessibility"
        case .screenRecording: "Screen Recording"
        }
    }

    /// Why SpaceWalk needs it, in one sentence.
    public var reason: String {
        switch self {
        case .microphone: "So SpaceWalk can hear you."
        case .speech: "Turns what you say into words."
        case .accessibility: "Lets SpaceWalk read buttons and fields, and click and type for you."
        case .screenRecording: "Lets SpaceWalk read text that apps only draw as a picture."
        }
    }

    var settingsPane: URL {
        let name = switch self {
        case .microphone: "Privacy_Microphone"
        case .speech: "Privacy_SpeechRecognition"
        case .accessibility: "Privacy_Accessibility"
        case .screenRecording: "Privacy_ScreenCapture"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(name)")!
    }

    public var state: PermissionState {
        switch self {
        case .microphone: Permissions.microphone()
        case .speech: Permissions.speech()
        case .accessibility: Permissions.accessibility(prompt: false)
        case .screenRecording: Permissions.screenRecording()
        }
    }
}

/// Keeps track of the four permissions. Until all are on, the app shows only onboarding.
///
/// The step to show is always the first permission that is missing, read from macOS, so a restart comes back
/// to the same step with nothing saved. It looks every second, so a grant or a switch turned off in System
/// Settings is noticed without a restart, where macOS tells a running app about it.
///
/// `ObservableObject`, because JevCore's `Observation` hides the module `@Observable` needs.
@MainActor
public final class PermissionGate: ObservableObject {
    @Published public private(set) var missing: [AppPermission]
    /// Asked for since the app opened. A second press opens System Settings: macOS shows its own dialog only once.
    @Published public private(set) var asked: Set<AppPermission> = []
    /// Called with false when a permission is lost and with true when all four are on again.
    public var onChange: ((Bool) -> Void)?

    private let read: @MainActor (AppPermission) -> PermissionState
    private var timer: Timer?

    public init(read: @escaping @MainActor (AppPermission) -> PermissionState = { $0.state }) {
        self.read = read
        missing = AppPermission.allCases.filter { read($0) != .authorized }
    }

    public var isOpen: Bool { missing.isEmpty }
    public var step: AppPermission? { missing.first }
    /// macOS may tell a running app about Screen Recording only after it is opened again.
    public var mayNeedReopen: Bool { step == .screenRecording && asked.contains(.screenRecording) }

    public func start() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        RunLoop.main.add(timer, forMode: .common)   // also while a menu or a dialog is open
        self.timer = timer
    }

    public func refresh() {
        let now = AppPermission.allCases.filter { read($0) != .authorized }
        guard now != missing else { return }
        let was = isOpen
        missing = now
        if was != isOpen { onChange?(isOpen) }
    }

    /// The button of one permission: macOS's own dialog the first time, System Settings after that.
    public func request(_ permission: AppPermission) async {
        let first = asked.insert(permission).inserted
        switch permission {
        case .microphone where read(.microphone) == .notDetermined: _ = await Permissions.requestMicrophone()
        case .speech where read(.speech) == .notDetermined: _ = await Permissions.requestSpeech()
        case .accessibility where first: _ = Permissions.accessibility(prompt: true)
        case .screenRecording where first: Permissions.requestScreenRecording()
        default: NSWorkspace.shared.open(permission.settingsPane)
        }
        refresh()
    }

    /// Opens a new copy of the app, then quits this one.
    public func reopen() {
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        #if AUDIO_FEED
        if CommandLine.arguments.contains("--audio-feed") {
            config.arguments = Array(CommandLine.arguments.dropFirst())
        }
        #endif
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { app, _ in
            guard app != nil else { return }
            Task { @MainActor in NSApplication.shared.terminate(nil) }
        }
    }
}
