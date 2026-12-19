import Combine
import CoreAudio
import CoreGraphics
import Foundation
import JevCore
import ServiceManagement

/// Hands-free listening: the microphone is on and `VoiceLoop` sends on only what `SpokenCommand`
/// takes. This owns every reason for it to be off, so one of them ending never overrules another, and it is what
/// the views read and press. Press and hold is the alternative (`isOn` false): the key opens the microphone then.
///
/// `ObservableObject`, because JevCore's `Observation` hides the module `@Observable` needs.
@MainActor
public final class HandsFree: ObservableObject {
    public enum Mode: String, CaseIterable { case off = "Off", listening = "Listening", always = "Always on" }
    private static let watchKey = "alwaysOnScreen"
    @Published private var always = UserDefaults.standard.bool(forKey: HandsFree.watchKey)
    @Published public private(set) var screenPaused = true
    public var mode: Mode { !isOn || muted ? .off : always && perception != nil ? .always : .listening }
    public var perception: MacPerception?
    public var enableLoginDefault = false
    public static let loginChoice = "handsFreeLoginConfigured"

    private func configureLogin() {
        guard enableLoginDefault, mode == .always, !UserDefaults.standard.bool(forKey: Self.loginChoice) else { return }
        // Only on first use. Respect later changes in either Settings window.
        UserDefaults.standard.set(true, forKey: Self.loginChoice)
        guard SMAppService.mainApp.status == .notRegistered else { return }
        do { try SMAppService.mainApp.register() }
        catch { log.log("login_registration_failed", [:]) }
    }
    private var revision = 0
    private var watching = false

    public func focusChanged() {
        if mode == .always { apply() }
    }

    public func select(_ mode: Mode) async {
        always = mode == .always
        UserDefaults.standard.set(always, forKey: Self.watchKey)
        if mode == .off { await setOn(false) }
        else {
            if !isOn { await setOn(true) }
            sleep(false)
            setMuted(false)
        }
        apply()
    }

    /// Hands-free, rather than press and hold.
    @Published public private(set) var isOn: Bool
    private static let sleepKey = "handsFreeSleeping"
    @Published public private(set) var sleeping = false
    public func sleep(_ on: Bool) {
        guard sleeping != on else { return }
        sleeping = on
        UserDefaults.standard.set(on, forKey: Self.sleepKey)
        loop.sleep(on)
        apply()
    }

    /// The person muted it with the button or key. Saved, so someone who
    /// muted it isn't listened to again after a restart or an update.
    @Published public private(set) var muted: Bool { didSet { UserDefaults.standard.set(muted, forKey: Self.mutedKey) } }
    static let mutedKey = "handsFreeMuted"
    /// Another app has the microphone (a call, a recording).
    @Published public private(set) var otherApp: MicrophoneUse.App?
    public var otherAppHasMic: Bool { otherApp != nil }
    /// The recognizer runs. It waits until a decision model can answer.
    @Published public private(set) var started = false
    /// The screen is locked, the Mac sleeps or another user is in front.
    private var away: Set<String> = []
    public var isAway: Bool { !away.isEmpty }
    /// The person is back: the screen is unlocked and awake, and this user is in front.
    public var onBack: (() -> Void)?
    /// A permission is missing.
    public var shut = false { didSet { apply() } }

    private let loop: VoiceLoop
    private let startup: LocalModelStartupHost
    private let log: RunLog
    private let findOtherApp: () -> MicrophoneUse.App?
    private var timer: Timer?
    private var starting = false
    private var recovering = false
    private var device: AudioDeviceID?

    private func checkInput() {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                  mScope: kAudioObjectPropertyScopeGlobal,
                                                  mElement: kAudioObjectPropertyElementMain)
        var current: AudioDeviceID = 0
        var size = UInt32(MemoryLayout.size(ofValue: current))
        if AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &current) == noErr {
            if let device, device != current { loop.deviceChanged() }
            device = current
        }
        let now = Mono.now()
        guard listening, !recovering, now >= retryAt, let reason = loop.recoveryReason(now: now) else { return }
        recovering = true
        log.log("speech_restart", ["reason": .string(reason)])
        Task {
            defer { recovering = false }
            do { try await loop.recover() }
            catch {
                retryAt = Mono.now() + 5
                log.log("speech_restart_failed", [:])
            }
            apply()
        }
    }
    private var retryAt: TimeInterval = 0

    public init(isOn: Bool, loop: VoiceLoop, startup: LocalModelStartupHost, log: RunLog, otherApp: @escaping () -> MicrophoneUse.App? = MicrophoneUse.byAnotherApp) {
        self.isOn = isOn; self.loop = loop; self.startup = startup; self.log = log; findOtherApp = otherApp
        muted = UserDefaults.standard.bool(forKey: Self.mutedKey)
        sleeping = UserDefaults.standard.bool(forKey: Self.sleepKey)
        loop.sleep(sleeping)
    }

    public var listening: Bool { isOn && started && mayListen }
    private var available: Bool { !muted && away.isEmpty && !shut }
    private var mayListen: Bool { available && (sleeping || mode != .always || !screenPaused) }

    /// What the app says about listening, in one line.
    public var line: String {
        if !isOn { return "Hold \(startup.shortcut.display) to talk" }
        if muted { return "Muted" }
        if sleeping { return "Asleep. Say “SpaceWalk, wake up”" }
        if otherAppHasMic { return "\(otherApp?.name ?? "Another app") is using the microphone. Say SpaceWalk first" }
        if mode == .always && screenPaused { return "Always on paused" }
        return listening ? "Listening. Say what you want, or start with “SpaceWalk”" : "Getting ready to listen"
    }

    public func start() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        tick()
    }

    public func stop() { timer?.invalidate(); timer = nil; shut = true }

    public func toggleMute() { setMuted(!muted) }
    public func setMuted(_ on: Bool) {
        guard muted != on else { return }
        muted = on
        log.log("listening", ["muted": .bool(on)])
        apply()
    }

    public func setAway(_ on: Bool, because reason: String) {
        let was = !away.isEmpty
        if on { away.insert(reason) } else { away.remove(reason) }
        apply()
        if was, away.isEmpty { onBack?() }
    }

    /// At launch: the notifications tell only what changes from now on. Call it once they are being watched, so
    /// coming back is seen.
    public func checkAway() {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { setAway(true, because: "locked"); return }
        if session["CGSSessionScreenIsLocked"] as? Bool ?? false { setAway(true, because: "locked") }
        if !(session[kCGSessionOnConsoleKey as String] as? Bool ?? true) { setAway(true, because: "another user") }
    }

    /// Hands-free or press and hold. Choosing hands-free also ends a mute: it was asked for just now.
    public func setOn(_ on: Bool) async {
        guard isOn != on else { return }
        if on { muted = false }
        isOn = on; retryAt = 0
        if !on {
            always = false
            UserDefaults.standard.set(false, forKey: Self.watchKey)
            apply()
        }
        log.log("listening", ["hands_free": .bool(on)])
        if started || !on { await loop.setHoldToTalk(!on, initiallyPaused: !mayListen) }
        tick()
    }

    private func tick() {
        if isOn { checkInput() }
        let other = isOn ? findOtherApp() : nil
        if other != otherApp {
            loop.requireName(other != nil)
            otherApp = other
            log.log("listening", ["other_app_has_mic": .bool(other != nil)])
        }
        if isOn, !started, !starting, mayListen, startup.canOpenPushToTalk, Mono.now() >= retryAt { begin() }
        apply()
    }

    /// Opens the recognizer once. A failure says why (`LocalModelStartupHost`) and is tried again after 30 s.
    private func begin() {
        starting = true
        Task {
            defer { starting = false }
            await loop.setHoldToTalk(false, initiallyPaused: !mayListen)
            await loop.setPaused(!mayListen, cancel: false)   // opening takes seconds, and `apply` keeps this right meanwhile
            guard case .allowed = await startup.beginPushToTalkPress() else { retryAt = Mono.now() + 30; return }
            started = true
            if !isOn { await loop.setHoldToTalk(true) }   // changed while it was opening
            apply()
        }
    }

    /// The timer calls this too, so the microphone always ends up where the flags say. What SpaceWalk is doing
    /// goes on: muting is not "stop", and a task that opens a call must not end itself.
    private func apply() {
        configureLogin()
        let watch = mode == .always && !sleeping && available && timer != nil
        if let perception, watch || watching {
            if watch != watching { revision += 1; watching = watch }
            let mine = revision
            if !watch && !screenPaused { screenPaused = true }
            Task {
                // Never coalesce away a stop, even if the person immediately switches back.
                guard !watch || mine == revision else { return }
                let blocked = await perception.watchScreen(watch)
                guard mine == revision, watch, blocked != screenPaused else { return }
                screenPaused = blocked
                if started || starting { await loop.setPaused(!mayListen, cancel: false) }
            }
        }
        guard isOn, started || starting else { return }   // also while it opens: muted then, it must not come on
        Task {
            guard isOn else { return }
            await loop.setPaused(!mayListen, cancel: false)
        }
    }
}
