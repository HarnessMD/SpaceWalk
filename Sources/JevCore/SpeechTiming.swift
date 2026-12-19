import Foundation
import Synchronization

/// Scoped to the spoken request and inherited by the panel's child tasks.
public final class SpeechTiming: Sendable {
    @TaskLocal public static var current: SpeechTiming?
    let start: TimeInterval?
    private let early: Action?
    var shortEndpoint: Bool { early != nil }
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
    /// Commands that say nothing without their object: "open ... the calculator", "close ... this tab".
    private static let needObject: Set<String> = [
        "open", "launch", "close", "quit", "switch", "go", "scroll", "search", "google", "find", "click", "press", "tap",
        "select", "choose", "pick", "type", "write", "play", "send", "email", "message", "text", "call", "reply", "delete",
        "remove", "create", "make", "add", "new", "set", "turn", "show", "read", "remind", "put", "move", "start",
    ]
    private static let openEnded: Set<String> = [
        "and", "then", "or", "to", "no", "actually", "aur", "phir", "um", "uh", "er", "the", "a", "an", "this", "that",
        "my", "your", "for", "of", "with", "from", "at", "by",
    ]
    private static let leadIns: Set<String> = [
        "can", "could", "would", "will", "you", "i", "want", "to", "please", "just", "now", "so", "ok", "okay", "hey",
        "and", "then", "um", "uh", "er",
    ]

    /// A pause inside a command, so that a slow speaker is not cut off and half of it run: after a verb without its
    /// object, a small word that must go on, a join, a correction, or part of an installed app's name.
    public static func unfinished(_ request: String, apps: [Config.AppEntry]) -> Bool {
        let phrase = Transcript.normalize(request, maxChars: .max)
        let words = phrase.split(separator: " ").map(String.init)
        guard let last = words.last, RecoveryCommand.parse(phrase) == nil else { return false }
        if needObject.contains(last), words.dropLast().allSatisfy(leadIns.contains) { return true }
        if ["turn on", "turn off", "switch on", "switch off", "look up"].contains(phrase) { return true }
        guard words.count > 1 else { return false }
        if openEnded.contains(last) { return true }
        guard let prefix = ["open ", "launch ", "switch to ", "go to ", "quit ", "close "].first(where: { phrase.hasPrefix($0) }) else { return false }
        var target = String(phrase.dropFirst(prefix.count))
        if target.hasPrefix("the ") { target.removeFirst(4) }
        var partial = false
        for app in apps {
            let name = Transcript.normalize(app.name, maxChars: .max)
            if name == target { return false }
            if name.hasPrefix(target) { partial = true }
        }
        return partial
    }

    /// Timing hint only. Never authorize an action or rewrite the request here.
    public static func wholeAction(_ request: String, apps: [Config.AppEntry]) -> Action? {
        var phrase = Transcript.normalize(request, maxChars: .max)
        if phrase.hasSuffix(" please") { phrase.removeLast(" please".count) }
        // Recognition can put the app before the verb. This only predicts timing.
        // The original words still have to pass the gate and produce this exact action.
        for suffix in [" kholo", " khol do"] where phrase.hasSuffix(suffix) {
            phrase = "open " + phrase.dropLast(suffix.count)
        }
        switch phrase {
        case "new tab", "open new tab", "open a new tab": return .workflow(.newTab)
        case "go forward": return .workflow(.forward)
        default: return earlyAction(phrase, apps: apps)
        }
    }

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
