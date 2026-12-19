import Foundation
import JevCore
import os

/// Feeds a recognizer into a CommandSession (plan Phase 3, section 9.5). Utterance boundaries
/// are decided by `UtteranceAssembler`; this class owns the tasks, the audio-level hint, and
/// pause. Text the session did not consume by a boundary is dropped: it was judged incomplete
/// or not a command, and the user stopped talking.
public final class VoiceLoop: @unchecked Sendable {
    public struct Status: Sendable, Equatable {
        public var listening = false
        public var utteranceId = ""
        public var text = ""
        public var isFinal = false
        public var micLoud = false
        public var lastLoudAt: TimeInterval?
        /// Smoothed microphone RMS (0...~0.5), for level meters.
        public var level: Float = 0
        /// Hold-to-talk is on: `listening` is true only while the key is held.
        public var holdToTalk = false
        /// Hands-free: the words are a request for SpaceWalk. `text` stays empty for everything else it hears.
        public var forMe = false
        /// It has made out words that may be a request, never which. Not while it sleeps or waits for its name.
        public var hearing = false
    }

    private let apps: [Config.AppEntry]
    private struct Input {
        let provider: any SpeechProvider
        let audio: AudioInput
    }
    private let input: OSAllocatedUnfairLock<Input>
    private var provider: any SpeechProvider { input.withLockUnchecked { $0.provider } }
    private var audio: AudioInput { input.withLockUnchecked { $0.audio } }
    private let replacement: (@Sendable (AudioInput) throws -> any SpeechProvider)?
    private let session: CommandSession
    private let onRequest: (@Sendable (String) -> Void)?
    private let pick: @Sendable (String) async -> PickerResult?
    private let notice: @Sendable (String) -> Void
    private let onWake: @Sendable () -> Void
    private let onMute: (@Sendable () -> Void)?
    private let acceptsFollowUp: @Sendable () async -> Bool
    private let needsName: (@Sendable () async -> Bool)?
    private let onNo: (@Sendable () -> Void)?
    private let onStatus: @Sendable (Status) -> Void
    public let loudThreshold: Float
    public let tickMs: Int

    private struct State {
        var status = Status()
        var assembler: UtteranceAssembler
        var nameOnly = false
        var sleeping = false
        var paused = false
        var holdToTalk = false
        /// The hold key came up: new words are ignored, and the utterance closes once the session
        /// has finished deciding and acting on it.
        var released = false
        /// Whether the hold's key is still down, and since when it has not been.
        var keyDown: @Sendable () -> Bool = { true }
        var keyUpSince: TimeInterval?
        var microphoneFailed = false
        var holdID = 0
        var lastSound: TimeInterval?
        var loudIntervals: [(end: TimeInterval, duration: TimeInterval)] = []
        var previousLevel: TimeInterval?
        var retryAfter: TimeInterval = 0
        var retryDelay: TimeInterval = 30
        var inputChanged = false
        var restarting = false
        var pendingSpeech: (timing: SpeechTiming, words: String, sound: TimeInterval?, until: TimeInterval)?
        // During the remainder of the ordinary window a revision can repeat the
        // already dispatched clause. Only the unsent tail goes through the gate.
        var dispatchedPrefix: (words: String, until: TimeInterval)?
        var restored = false
        var followUntil: TimeInterval = 0

        mutating func discardPending() {
            dispatchedPrefix = nil
            pendingSpeech?.timing.continued()
            pendingSpeech = nil
        }

        /// Audio and transcript callbacks share this lock. Only the one that
        /// beats dispatch restores the finalized prefix into the new utterance.
        mutating func continuePhrase(at time: TimeInterval) {
            guard let pending = pendingSpeech else { return }
            pendingSpeech = nil
            guard !paused, !holdToTalk else { return }
            guard pending.timing.continued() else {
                if !pending.timing.cancelled && time < pending.until {
                    dispatchedPrefix = (pending.words, pending.until)
                }
                return
            }
            restored = true
            lastSound = pending.sound
            _ = assembler.apply(segmentText: pending.words, isFinal: true, at: time)
        }
        /// Words the recognizer had not finalized when a hold was released (or hands-free, at a pause or a "stop"). Its segment can span
        /// the release, so it may send them again (alone, or ahead of the next hold's words); they
        /// were already acted on, so only what follows them counts.
        var carryOver: String?
        var tasks: [Task<Void, Never>] = []
        var lastLevelPublish: TimeInterval = 0
        /// Room noise floor: follows the level down quickly and up slowly, so "loud" means louder
        /// than the room, not louder than a fixed number.
        var noiseFloor: Float = 0.005
    }
    private let state: OSAllocatedUnfairLock<State>

    /// - Parameter onRequest: takes what was said, as one request (the agent panel's `submit`). With it the session
    ///   decides nothing: it only gets the stop words, at once. In hold-to-talk a request is everything said in
    ///   one hold, when the key comes up. Hands-free it is one phrase, when the voice stops, and only if
    ///   `SpokenCommand` says it is for SpaceWalk. Only the on-device picker sees other speech.
    /// - Parameter onMute: "stop listening" was said, hands-free.
    /// - Parameter needsName: hands-free, whether only a phrase that starts with "SpaceWalk" counts now. Asked for
    ///   each request: after a takeover or a stop, a voice in the room must not start SpaceWalk again.
    /// - Parameter onNo: "no" was said on its own, hands-free: it declines a card that is waiting.
    public init(provider: any SpeechProvider, audio: AudioInput, session: CommandSession, loudThreshold: Float = 0.015,
                utteranceGapMs: Int = 1500, tickMs: Int = 100, onStatus: @escaping @Sendable (Status) -> Void = { _ in },
                apps: [Config.AppEntry] = [],
                acceptsFollowUp: @escaping @Sendable () async -> Bool = { false },
                replacement: (@Sendable (AudioInput) throws -> any SpeechProvider)? = nil,
                onRequest: (@Sendable (String) -> Void)? = nil, onMute: (@Sendable () -> Void)? = nil, needsName: (@Sendable () async -> Bool)? = nil,
                onWake: @escaping @Sendable () -> Void = {},
                pick: @escaping @Sendable (String) async -> PickerResult? = { _ in nil },
                notice: @escaping @Sendable (String) -> Void = { _ in },
                onNo: (@Sendable () -> Void)? = nil) {
        self.apps = apps; self.notice = notice; self.pick = pick; self.onWake = onWake
        self.input = OSAllocatedUnfairLock(uncheckedState: Input(provider: provider, audio: audio))
        self.replacement = replacement
        self.session = session
        self.loudThreshold = loudThreshold; self.tickMs = tickMs
        self.acceptsFollowUp = acceptsFollowUp
        self.onRequest = onRequest; self.onMute = onMute; self.needsName = needsName; self.onNo = onNo; self.onStatus = onStatus
        self.state = OSAllocatedUnfairLock(uncheckedState: State(assembler: UtteranceAssembler(gapMs: utteranceGapMs)))
        audio.onlyWhile { [state] in state.withLockUnchecked { !$0.paused } }
    }

    public func requireName(_ on: Bool) {
        state.withLockUnchecked { s in
            guard s.nameOnly != on else { return }
            s.nameOnly = on
            s.discardPending()
            if !s.assembler.volatile.isEmpty { s.carryOver = s.assembler.volatile }
            Self.clearPhrase(&s)
        }
        publish()
    }

    public func sleep(_ on: Bool) {
        state.withLockUnchecked { s in
            guard s.sleeping != on else { return }
            s.sleeping = on
            s.followUntil = 0
            s.discardPending()
            Self.clearPhrase(&s)
        }
        publish()
    }

    public func answered(at now: TimeInterval = Mono.now()) {
        state.withLockUnchecked { $0.followUntil = now + 8 }
    }

    public var status: Status { state.withLockUnchecked { $0.status } }
    public var isPaused: Bool { state.withLockUnchecked { $0.paused } }
    /// The last hold did not open because the microphone would not start.
    public var microphoneFailed: Bool { state.withLockUnchecked { $0.microphoneFailed } }
    public var isHoldToTalk: Bool { state.withLockUnchecked { $0.holdToTalk } }
    /// Something was said in the hold that is open: words have arrived, or sound louder than the room.
    public var heardSpeech: Bool { state.withLockUnchecked { !$0.paused && (!$0.assembler.text.isEmpty || $0.lastSound != nil) } }

    public func deviceChanged() {
        state.withLockUnchecked { $0.inputChanged = true }
    }

    public func recoveryReason(now: TimeInterval) -> String? {
        state.withLockUnchecked { s in
            guard replacement != nil, !s.paused, !s.holdToTalk, !s.restarting else { return nil }
            if s.inputChanged { return "input_changed" }
            guard now >= s.retryAfter else { return nil }
            let loud = s.loudIntervals.reduce(0.0) { total, interval in
                total + max(0, min(interval.duration, interval.end - (now - 5)))
            }
            if loud >= 2 { return "no_transcript" }
            return nil
        }
    }

    /// Each provider finishes its streams on stop. Recreate both, sharing speaker suppression.
    public func recover() async throws {
        guard let replacement else { return }
        state.withLockUnchecked { s in
            s.restarting = true
            if !s.inputChanged {
                s.retryAfter = Mono.now() + s.retryDelay
                s.retryDelay = min(300, 2 * s.retryDelay)
            }
            s.inputChanged = false
            s.loudIntervals.removeAll()
            s.previousLevel = nil
            s.carryOver = nil
        }
        defer { state.withLockUnchecked { $0.restarting = false } }
        await stop()
        let next = AudioInput(sharingMuteWith: audio)
        next.onlyWhile { [state] in state.withLockUnchecked { !$0.paused } }
        do {
            let newProvider = try replacement(next)
            input.withLockUnchecked { $0 = Input(provider: newProvider, audio: next) }
            try await start()
        } catch {
            deviceChanged()
            throw error
        }
    }

    public func start() async throws {
        (provider as? SpeechTranscriberProvider)?.discardHistory()
        (provider as? SFSpeechProvider)?.discardHistory()
        try await provider.start()
        let t1 = Task { [weak self] in
            guard let self else { return }
            for await ev in self.provider.events { await self.handle(ev) }
        }
        let t2 = Task { [weak self] in
            guard let self else { return }
            for await l in self.audio.levels { await self.handle(level: l) }
        }
        let t3 = Task { [weak self] in
            while let self, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(self.tickMs))
                await self.tick()
            }
        }
        // On its own, so nothing the other tasks wait for can keep the microphone on.
        let t4 = Task { [weak self] in
            while let self, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(self.tickMs))
                await self.closeIfKeyIsUp()
            }
        }
        // Hold-to-talk is set up paused: opening the recognizer on the first press is not listening yet.
        state.withLockUnchecked { $0.tasks = [t1, t2, t3, t4]; $0.status.listening = !$0.paused }
        publish()
    }

    public func stop() async {
        let tasks = state.withLockUnchecked { s -> [Task<Void, Never>] in
            let tasks = s.tasks
            s.tasks = []
            s.discardPending()
            Self.clearPhrase(&s)
            s.status.listening = false
            return tasks
        }
        tasks.forEach { $0.cancel() }
        await provider.stop()
        publish()
    }

    /// Pause: the microphone goes off, and in-flight work is cancelled unless `cancel` is false.
    /// Resume starts a fresh utterance.
    public func setPaused(_ paused: Bool, cancel: Bool = true) async {
        let changed = state.withLockUnchecked { s -> Bool in
            guard s.paused != paused else { return false }
            s.discardPending()
            s.loudIntervals.removeAll()
            s.previousLevel = nil
            s.paused = paused; s.status.listening = !paused
            if paused, !s.holdToTalk, !s.assembler.volatile.isEmpty { s.carryOver = s.assembler.volatile }
            return true
        }
        guard changed else { return }
        try? audio.sync()
        if paused, cancel { await session.cancelAll(.paused) }
        await boundary(reason: paused ? "paused" : "resumed")
    }

    // MARK: Hold-to-talk (review 2026-09-28, item 3c)

    /// Switches between always listening and hold-to-talk. Hold-to-talk starts closed: nothing is
    /// heard, decided, or sent to Jev until the key is held (for meetings, demos, narration).
    public func setHoldToTalk(_ on: Bool, initiallyPaused: Bool = false) async {
        let changed = state.withLockUnchecked { s -> Bool in
            guard s.holdToTalk != on else { return false }
            s.holdToTalk = on; s.status.holdToTalk = on; s.released = false; s.carryOver = nil
            return true
        }
        guard changed else { return }
        await setPaused(on || initiallyPaused)
        try? audio.sync()
        publish()
    }

    /// The hold key went down: listen, starting a fresh utterance. Returns whether it now listens.
    /// - Parameter keyDown: whether the key is still held. The first press opens the microphone, which can
    ///   take seconds (macOS asks for it), and the key may be up by then. Its `holdEnded` has come and gone,
    ///   so a hold opened now would never end: nothing would be sent and the microphone would stay on. It is
    ///   asked under the lock `holdEnded` takes, so a release is either seen here or ends the hold.
    @discardableResult
    public func holdBegan(while keyDown: @escaping @Sendable () -> Bool = { true }) async -> Bool {
        let opened = state.withLockUnchecked { s -> Bool in
            guard s.holdToTalk, s.paused, keyDown() else { return false }
            s.paused = false; s.released = false; s.status.listening = true
            s.holdID += 1
            s.keyDown = keyDown; s.keyUpSince = nil; s.microphoneFailed = false
            return true
        }
        guard opened else { return false }
        do { try audio.sync() } catch {
            state.withLockUnchecked { $0.paused = true; $0.status.listening = false; $0.microphoneFailed = true }
            publish()
            return false
        }
        await boundary(reason: "hold")
        return true
    }

    /// The budget includes commitSegment, which can suspend past the key-up deadline.
    /// - Parameter up: when the key came up. Every stage of the request is timed from it.
    public func holdEnded(drainMs: Int = 600, at up: TimeInterval = Mono.now()) async {
        guard let id = state.withLockUnchecked({ s -> Int? in
            guard s.holdToTalk, !s.paused else { return nil }
            s.keyUpSince = up
            return s.holdID
        }) else { return }
        let deadline = up + Double(min(600, max(0, drainMs))) / 1000
        var commit: Task<Void, Never>?
        defer { commit?.cancel() }
        while true {
            let (ready, needsCommit) = state.withLockUnchecked { s in
                let final = s.assembler.allFinal && !s.assembler.text.isEmpty
                    && s.assembler.lastChangeAt >= (s.lastSound ?? 0)
                // Arrival of a final chunk does not prove it covers the last syllable.
                let quiet = Mono.now() - (s.lastSound ?? up) >= 0.350
                return (s.holdID != id || s.paused || (final && quiet), !final)
            }
            if ready || Mono.now() >= deadline || Task.isCancelled { break }
            if needsCommit, commit == nil {
                commit = Task { [provider] in
                    guard !Task.isCancelled else { return }
                    await provider.commitSegment()
                }
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        await closeHold(id: id, up: up)
    }

    private func closeHold(id: Int, up: TimeInterval) async {
        let final: TranscriptRevision? = state.withLockUnchecked { s in
            guard s.holdID == id, s.holdToTalk, !s.paused else { return nil }
            s.paused = true; s.released = true; s.status.listening = false
            s.status.level = 0; s.status.micLoud = false
            s.carryOver = s.assembler.volatile.isEmpty ? nil : s.assembler.volatile
            return s.assembler.releaseFinal(at: Mono.now())
        }
        try? audio.sync()
        publish()
        if let final {
            let timeline = RequestTimeline(origin: up, source: .hold)
            timeline.mark(.speechFinal)
            await RequestTimeline.$current.withValue(timeline) {
                await SpeechTiming.$current.withValue(SpeechTiming(start: up)) { await forward(final) }
            }
        }
    }

    /// The hard rule: with the key up, listening is closed within a second, whatever happened to
    /// `holdEnded` (missed, or still waiting for the recognizer).
    static let keyUpLimit: TimeInterval = 0.7
    private func closeIfKeyIsUp() async {
        let now = Mono.now()
        let overdue = state.withLockUnchecked { s -> (Int, TimeInterval)? in
            guard s.holdToTalk, !s.paused, !s.keyDown() else { s.keyUpSince = nil; return nil }
            let since = s.keyUpSince ?? now
            s.keyUpSince = since
            return now - since >= Self.keyUpLimit ? (s.holdID, since) : nil
        }
        if let (id, up) = overdue { await closeHold(id: id, up: up) }
    }

    // MARK: Events

    private var sendsRequests: Bool { onRequest != nil && isHoldToTalk }
    private var handsFree: Bool { onRequest != nil && !isHoldToTalk }
    /// Default for free text and commands outside the short allowlist.
    static let phraseQuietMs = 700.0

    private func forward(_ rev: TranscriptRevision) async {
        guard let onRequest, !Spans.isKillPhrase(rev.text) else { return await session.handleTranscript(rev) }
        if rev.isFinal { onRequest(rev.text) }
    }

    private func handle(_ ev: SpeechEvent) async {
        guard case .transcript(let t) = ev else { return }
        let handsFree = handsFree
        let rev: TranscriptRevision? = state.withLockUnchecked { s in
            guard !s.paused, !Task.isCancelled else { return nil }
            if !t.segmentText.isEmpty {
                s.loudIntervals.removeAll()
                s.retryAfter = 0
                s.retryDelay = 30
            }
            var text = t.segmentText
            if let prev = s.carryOver {
                if let tail = Transcript.stripConsumed(raw: text, consumedPrefix: prev) { text = tail } else { s.carryOver = nil }
                if t.isFinal { s.carryOver = nil }   // that segment is done; the next one is new speech
                if text.isEmpty { return nil }
            }
            if !text.isEmpty {
                if SpokenCommand.isStop(text) { s.discardPending() }
                else { s.continuePhrase(at: t.at) }
            }
            if let prefix = s.dispatchedPrefix {
                if t.isFinal || t.at >= prefix.until { s.dispatchedPrefix = nil }
                if t.at < prefix.until {
                    // Once a revision starts here, cover its eventual final copy too.
                    if !t.isFinal { s.dispatchedPrefix?.until = .infinity }
                    let said = Transcript.normalize(text, maxChars: .max)
                    let sent = Transcript.normalize(prefix.words, maxChars: .max)
                    if said == sent || said.hasPrefix(sent + " "),
                       let tail = Transcript.stripConsumed(raw: text, consumedPrefix: prefix.words) {
                        text = tail
                    }
                    s.restored = !text.isEmpty
                }
            }
            let r = s.assembler.apply(segmentText: text, isFinal: t.isFinal, at: t.at)
            if handsFree && s.sleeping { return nil }
            let addressed = handsFree ? SpokenCommand.addressed(s.assembler.text) : (named: false, request: nil)
            if handsFree && s.nameOnly && !addressed.named {
                return SpokenCommand.isStop(text) || SpokenCommand.isStop(s.assembler.text) ? r : nil
            }
            // Live mode can act on partial words. Keep unnamed speech here until the gate accepts it.
            let waitForGate = handsFree && !addressed.named && (s.lastSound ?? s.assembler.lastChangeAt) >= s.followUntil
            let forMe = !handsFree ? s.assembler.text : (waitForGate ? nil : addressed.request)
            s.status.text = forMe ?? ""; s.status.forMe = handsFree && forMe != nil
            s.status.isFinal = false; s.status.utteranceId = s.assembler.utteranceId
            return r
        }
        publish()
        guard handsFree else { if let rev { await forward(rev) }; return }
        // Nothing goes on before the phrase has ended, except "stop": at once, also right after other words.
        guard let rev, let said = [rev.text, t.segmentText].first(where: SpokenCommand.isStop) else { return }
        state.withLockUnchecked { $0.followUntil = 0 }
        if SpokenCommand.isMute(said) { sleep(true); onMute?() }
        else { notice("Stopped") }
        state.withLockUnchecked { s in if !s.assembler.volatile.isEmpty { s.carryOver = s.assembler.volatile } }
        await session.cancelAll(.killPhrase)
        await boundary(reason: "stop")
    }

    func handle(level: AudioLevel) async {
        let (loud, changed) = state.withLockUnchecked { s -> (Bool, Bool) in
            let f = s.noiseFloor
            s.noiseFloor = level.rms < f ? f + (level.rms - f) * 0.2 : f + (level.rms - f) * 0.004
            let loud = level.rms >= max(loudThreshold, s.noiseFloor * 3)
            let duration = min(0.15, level.at - (s.previousLevel ?? level.at))
            s.previousLevel = level.at
            if loud && !s.paused {
                s.loudIntervals.removeAll { $0.end <= level.at - 5 }
                if duration > 0 { s.loudIntervals.append((level.at, duration)) }
                s.continuePhrase(at: level.at)
                s.lastSound = level.at
                s.status.lastLoudAt = level.at
                s.assembler.noteLoud(at: level.at)
            }
            let was = s.status.micLoud; s.status.micLoud = loud
            // Fast attack, slow release, so the meter follows syllables without flicker.
            s.status.level = level.rms > s.status.level ? level.rms : s.status.level * 0.8 + level.rms * 0.2
            let due = level.at - s.lastLevelPublish >= 0.05
            if due || was != loud { s.lastLevelPublish = level.at }
            return (loud, was != loud || due)
        }
        if loud { await session.noteAudio(loudAt: level.at) }
        if changed { publish() }
    }

    private func tick() async {
        let now = Mono.now()
        // A released hold: let the session finish, then close the utterance.
        if state.withLockUnchecked({ $0.released }) {
            await session.tick()
            if await session.isIdle {
                state.withLockUnchecked { $0.released = false }
                await boundary(reason: "released")
            }
            return
        }
        if handsFree { return await endPhrase(now: now) }
        // A request ends when the key comes up, never at a pause: the words before it would be lost.
        if sendsRequests { return }
        // A finalized, briefly quiet utterance becomes a final revision (see UtteranceAssembler).
        let final: TranscriptRevision? = state.withLockUnchecked { s in
            guard !s.paused, let f = s.assembler.pendingFinal(now: now) else { return nil }
            s.status.isFinal = true
            return f
        }
        if let final { publish(); await session.handleTranscript(final) }
        await session.tick()
        let (close, hasText, allFinal, quiet) = state.withLockUnchecked { s in
            (s.assembler.shouldClose(now: now), !s.assembler.text.isEmpty, s.assembler.allFinal, s.assembler.quietMs(now: now))
        }
        guard hasText else { return }
        if close { await boundary(reason: "silence"); return }
        // A tail the recognizer has not finalized after the gap: ask it to (bounded; a no-op
        // for providers that finalize on their own). Never close an utterance around a volatile
        // tail, or its finalized copy would arrive as a new utterance and fire again.
        guard allFinal else {
            if quiet >= Double(state.withLockUnchecked { $0.assembler.gapMs }) { await provider.commitSegment() }
            return
        }
        let idle = await session.isIdle
        let consumed = await session.isConsumedEntirely
        if idle && consumed { await boundary(reason: "consumed") }
    }

    /// Hands-free: the voice stopped. The phrase goes to the panel if it is for SpaceWalk, and is forgotten either way.
    private func endPhrase(now: TimeInterval) async {
        let (phrase, sound, inactive, restored) = state.withLockUnchecked { s in
            if let pending = s.pendingSpeech, !pending.timing.pending, now >= pending.until {
                s.pendingSpeech = nil
            }
            return (s.assembler, s.lastSound, s.paused || s.holdToTalk, s.restored)
        }
        guard !inactive, !phrase.text.isEmpty else { return }
        let ordinary = phrase.quietMs(now: now) >= Self.phraseQuietMs
        let sleeping = state.withLockUnchecked { $0.sleeping }
        if sleeping {
            guard ordinary else { return }
            guard phrase.allFinal else { await provider.commitSegment(); return }
            let wake = state.withLockUnchecked { s in
                guard s.sleeping, !s.paused, s.assembler == phrase, s.lastSound == sound else { return false }
                Self.clearPhrase(&s)
                return SpokenCommand.isWake(phrase.text)
            }
            if wake { onWake() }
            return
        }
        // Start draining the recognizer while the silence window is still running.
        // Even an exact match cannot run until its segment is final.
        let quiet = now - (sound ?? phrase.wordsChangedAt)
        guard ordinary || (!restored && quiet >= 0.18 && now - phrase.wordsChangedAt >= 0.15) else { return }
        let (named, parsed) = SpokenCommand.addressed(phrase.text)
        if ordinary, phrase.quietMs(now: now) < 1200,
           SpokenCommand.unfinished(parsed ?? phrase.text, apps: apps) { return }
        var request = parsed
        // Keep unnamed recovery phrases out of the general picker outside the follow-up window.
        if request == nil, ordinary, phrase.allFinal,
           let followUp = SpokenCommand.request(in: phrase.text, recentRequest: true),
           RecoveryCommand.parse(followUp) != nil {
            guard await acceptsFollowUp() else {
                state.withLockUnchecked { s in
                    if s.assembler == phrase, s.lastSound == sound { Self.clearPhrase(&s) }
                }
                return
            }
            request = followUp
        }
        let fast = ordinary ? nil : SpokenCommand.wholeAction(request ?? phrase.text, apps: apps)
        guard ordinary || fast != nil else { return }
        guard phrase.allFinal else { await provider.commitSegment(); return }
        // A final chunk preceding the latest speech may still have a tail in the recognizer.
        guard ordinary || (quiet >= 0.3 && phrase.lastChangeAt >= (sound ?? 0)) else { return }
        let mention = named ? nil : SpokenCommand.removingMention(phrase.text)
        if !named && mention == nil && state.withLockUnchecked({ $0.nameOnly }) {
            state.withLockUnchecked { s in
                if s.assembler == phrase, s.lastSound == sound { Self.clearPhrase(&s) }
            }
            return
        }
        let follow = state.withLockUnchecked { (sound ?? phrase.lastChangeAt) < $0.followUntil }
        let restricted = named || mention != nil ? false : (await needsName?() ?? false)
        let body = mention ?? phrase.text
        let needsPick = request == nil || restricted
        let candidate: PickerResult?
        let accepted: String?
        let suggestName: Bool
        // A recovery phrase has already passed its own rule above. The picker doesn't know these.
        let recovery = request.flatMap(RecoveryCommand.parse) != nil
        if !named && mention == nil && !follow && !restricted && !recovery && !SpokenCommand.isNo(body) {
            candidate = await pick(body)
            let pass = SpokenCommand.acceptsUnnamed(body, matchesRule: request != nil, pick: candidate)
            accepted = pass ? (request ?? body) : nil
            suggestName = !pass && request != nil && (candidate?.noneProbability ?? 1) < 0.9
        } else {
            let canPick = follow || mention != nil || !SpokenCommand.startsWithPlay(body)
            candidate = needsPick && !named && canPick && !SpokenCommand.isNo(body)
                ? await pick(body) : nil
            let picked = (!restricted || follow) && SpokenCommand.confident(candidate)
            accepted = needsPick ? (picked ? body : nil) : request
            suggestName = (restricted && request != nil) || SpokenCommand.likely(candidate)
        }
        let allowed = accepted != nil
        // Leave rejected words in the assembler until the ordinary boundary. A
        // continuation can change the gate verdict. Never prompt on a prefix.
        if !ordinary && !allowed { return }

        // Don't erase a continuation that arrived during the name check. Install
        // cancellation before releasing the same lock used for audio and words.
        let ordinaryAt = max(sound ?? 0, phrase.lastChangeAt) + Self.phraseQuietMs / 1000
        let timing = SpeechTiming(start: sound, early: fast, ordinaryAt: ordinaryAt)
        let consumed = state.withLockUnchecked { s -> Bool in
            guard !s.paused, !s.sleeping, named || mention != nil || !s.nameOnly, !s.holdToTalk, s.assembler == phrase, s.lastSound == sound else { return false }
            s.pendingSpeech = allowed && fast != nil ? (timing, phrase.text, sound, ordinaryAt) : nil
            Self.clearPhrase(&s)
            return true
        }
        guard consumed else { return }
        await session.endUtterance(reason: "phrase")
        publish()
        if named && request == nil { answered(); notice("I’m listening"); return }
        if SpokenCommand.isNo(phrase.text) { onNo?(); return }
        guard allowed, let request = accepted, !timing.cancelled else {
            if suggestName { notice("Say SpaceWalk first") }
            return
        }
        // Hands-free has no key: the last sound is the end of speech, and now is when its words were final.
        if needsPick && candidate != nil { notice("Got it") }
        let timeline = RequestTimeline(origin: sound ?? now, source: .handsFree)
        timeline.mark(.speechFinal)
        RequestTimeline.$current.withValue(timeline) {
            SpeechTiming.$current.withValue(timing) { onRequest?(request) }
        }
    }

    private static func clearPhrase(_ s: inout State) {
        s.assembler.close()
        s.restored = false
        s.dispatchedPrefix = nil
        s.lastSound = nil
        s.status.text = ""; s.status.forMe = false; s.status.isFinal = false
        s.status.utteranceId = s.assembler.utteranceId
    }

    private func boundary(reason: String) async {
        let hadText = state.withLockUnchecked { s -> Bool in
            s.discardPending()
            let hadText = !s.assembler.text.isEmpty
            Self.clearPhrase(&s)
            return hadText
        }
        if hadText || reason == "paused" { await session.endUtterance(reason: reason) }
        publish()
    }

    private func publish() {
        onStatus(state.withLockUnchecked { s in
            s.status.hearing = !s.assembler.text.isEmpty && !s.sleeping && (!s.nameOnly || s.status.forMe)
            return s.status
        })
    }
}
