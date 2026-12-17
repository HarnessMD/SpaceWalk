import Foundation
import Synchronization

/// Scoped to the spoken request and inherited by the panel's child tasks.
public final class SpeechTiming: Sendable {
    @TaskLocal public static var current: SpeechTiming?
    private let start: TimeInterval?
    private let early: Action?
    private let ordinaryAt: TimeInterval
    private struct State {
        var cancelled = false
        var dispatched = false
        var decisionLogged = false
        var inputLogged = false
    }
    private let state = Mutex(State())

    public init(start: TimeInterval?, early: Action? = nil, ordinaryAt: TimeInterval = 0) {
        self.start = start
        self.early = early
        self.ordinaryAt = ordinaryAt
    }

    /// Only the first interruption before dispatch can recover the original words.
    @discardableResult
    public func continued() -> Bool {
        state.withLock {
            guard !$0.dispatched, !$0.cancelled else { return false }
            $0.cancelled = true
            return true
        }
    }

    public var pending: Bool { state.withLock { !$0.cancelled && !$0.dispatched } }

    public var cancelled: Bool { state.withLock { $0.cancelled } }

    /// The same lock orders continued speech and the first dispatch. Once claimed,
    /// further speech cannot revise this request.
    func claim() -> Bool {
        state.withLock {
            guard !$0.cancelled else { return false }
            $0.dispatched = true
            return true
        }
    }

    /// A different model pick or a confirmation must wait out the ordinary window.
    func waitIfNeeded(for candidate: Candidate? = nil) async -> Bool {
        if let early, candidate?.action != early || (candidate?.repeats ?? 1) > 1 {
            let delay = ordinaryAt - Mono.now()
            if delay > 0 {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return false }
            }
            // Now an ordinary request. In particular a spoken reply or background
            // noise while a confirmation is visible cannot invalidate the card.
            return !Task.isCancelled && claim()
        }
        return !cancelled && !Task.isCancelled
    }

    func decision(_ log: RunLog, at: TimeInterval) {
        guard let start, state.withLock({ s in
            guard !s.decisionLogged else { return false }
            s.decisionLogged = true
            return true
        }) else { return }
        log.log("speech_decision", ["ms": .number((at - start) * 1000)])
    }

    func input(_ log: RunLog, at: TimeInterval) {
        guard let start, state.withLock({ s in
            guard !s.inputLogged else { return false }
            s.inputLogged = true
            return true
        }) else { return }
        log.log("speech_first_input", ["ms": .number((at - start) * 1000)])
    }
}

extension SpokenCommand {
    /// Only after request(in:) and the wake-name check. Match the entire request.
    public static func earlyAction(_ request: String, apps: [Config.AppEntry]) -> Action? {
        let phrase = Transcript.normalize(request, maxChars: .max)
        switch phrase {
        case "scroll down": return .scroll(direction: .down, amount: .page)
        case "scroll up": return .scroll(direction: .up, amount: .page)
        case "go back": return .goBack
        default: break
        }
        guard let prefix = ["open ", "launch ", "switch to ", "go to "].first(where: { phrase.hasPrefix($0) }) else { return nil }
        let target = String(phrase.dropFirst(prefix.count))
        var match: Config.AppEntry?
        for app in apps {
            let name = Transcript.normalize(app.name, maxChars: .max)
            let chrome = app.bundleId == "com.google.Chrome" && target == "chrome"
            if name.hasPrefix(target + " ") || (target == "chrome" && name.hasPrefix("google chrome ")) { return nil }
            guard name == target || chrome else { continue }
            guard match == nil else { return nil }
            match = app
        }
        guard let app = match else { return nil }
        let id = app.bundleId.lowercased()
        guard !id.isEmpty, !Config.denyApps.contains(where: { $0.lowercased() == id }),
              !LockedListGate.shellApps.contains(id), !LockedListGate.systemApps.contains(id) else { return nil }
        return .openApp(bundleId: app.bundleId, name: app.name)
    }
}
