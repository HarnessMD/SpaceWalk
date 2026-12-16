import Foundation

/// Records `TranscriptRevision` and utterance-end events emitted onto the single core
/// transcript seam (`docs/SEAMS.md`). Useful for fixture tests and offline harnesses.
public actor TranscriptRevisionRecorder {
    public struct UtteranceEnd: Codable, Sendable, Equatable {
        public var id: String
        public var reason: String

        public init(id: String, reason: String) {
            self.id = id
            self.reason = reason
        }
    }

    public private(set) var revisions: [TranscriptRevision] = []
    public private(set) var endedUtterances: [UtteranceEnd] = []

    public init() {}

    public func record(_ revision: TranscriptRevision) {
        revisions.append(revision)
    }

    public func recordEnd(id: String, reason: String) {
        endedUtterances.append(UtteranceEnd(id: id, reason: reason))
    }

    public var finalRevisions: [TranscriptRevision] {
        revisions.filter(\.isFinal)
    }

    public func reset() {
        revisions = []
        endedUtterances = []
    }
}

/// Push-to-talk utterance controller (the default voice capture mode, OPEN-6).
///
/// Stays closed until `pressBegan(at:)` is called; any transcript arriving while the key is
/// not held is dropped. On `pressEnded(at:)`, everything spoken during the hold is emitted
/// once as a final `VoiceTranscript` (with `addressee.forMe = true`, because the hotkey
/// decides `forMe` in push-to-talk) and bridged into the core strictly as a
/// `TranscriptRevision` (`asTranscriptRevision`), where `CommandSession` / `UtteranceAssembler`
/// owns `Utterance` and `intentEpoch`.
public actor PushToTalkPipeline {
    public typealias RevisionHandler = @Sendable (TranscriptRevision) async -> Void
    public typealias UtteranceEndHandler = @Sendable (String, String) async -> Void

    public nonisolated let config: VoiceModeConfig
    private let onRevision: RevisionHandler
    private let onEndUtterance: UtteranceEndHandler

    private var assembler: UtteranceAssembler
    private var held = false
    private var startedAt: TimeInterval?
    private var revision = 0
    private var carryOver: String?

    private static let hotkeyAddressee = AddresseeDecision(
        forMe: true,
        confidence: 1.0,
        reason: "push-to-talk key held"
    )

    public init(
        config: VoiceModeConfig = VoiceModeConfig(),
        utteranceGapMs: Int = 1500,
        onRevision: @escaping RevisionHandler = { _ in },
        onEndUtterance: @escaping UtteranceEndHandler = { _, _ in }
    ) {
        self.config = config
        self.assembler = UtteranceAssembler(gapMs: utteranceGapMs)
        self.onRevision = onRevision
        self.onEndUtterance = onEndUtterance
    }

    public var isHeld: Bool { held }
    public var currentText: String { assembler.text }
    public var currentUtteranceId: String { assembler.utteranceId }

    /// The push-to-talk key went down: open the gate for a fresh utterance.
    public func pressBegan(at now: TimeInterval) async {
        guard !held else { return }
        held = true
        startedAt = now
        revision = 0
    }

    /// Ingest one recognizer event. Ignored whenever push-to-talk is not currently held.
    @discardableResult
    public func ingest(segmentText: String, isFinal: Bool, at now: TimeInterval) async -> VoiceTranscript? {
        guard held else { return nil }
        var text = segmentText
        if let prev = carryOver {
            if let tail = Transcript.stripConsumed(raw: text, consumedPrefix: prev) {
                text = tail
            } else {
                carryOver = nil
            }
            if isFinal { carryOver = nil }
            if text.isEmpty { return nil }
        }
        guard let rev = assembler.apply(segmentText: text, isFinal: isFinal, at: now) else {
            return nil
        }
        revision += 1
        let transcript = VoiceTranscript(
            utteranceId: rev.utteranceId,
            revision: revision,
            rawText: rev.text,
            isFinal: false,
            mode: .pushToTalk,
            startedAt: startedAt ?? now,
            updatedAt: now,
            addressee: Self.hotkeyAddressee
        )
        await onRevision(transcript.asTranscriptRevision)
        return transcript
    }

    /// The push-to-talk key was released: emit the accumulated utterance once as final, close
    /// the gate, and notify the core transcript seam.
    @discardableResult
    public func pressEnded(at now: TimeInterval) async -> VoiceTranscript? {
        guard held else { return nil }
        held = false
        carryOver = assembler.volatile.isEmpty ? nil : assembler.volatile
        let uid = assembler.utteranceId
        let start = startedAt ?? now
        startedAt = nil
        let finalRev = assembler.releaseFinal(at: now)
        _ = assembler.close()

        guard let finalRev else {
            await onEndUtterance(uid, "push_to_talk_empty")
            return nil
        }
        revision += 1
        let transcript = VoiceTranscript(
            utteranceId: finalRev.utteranceId,
            revision: revision,
            rawText: finalRev.text,
            isFinal: true,
            mode: .pushToTalk,
            startedAt: start,
            updatedAt: now,
            addressee: Self.hotkeyAddressee,
            turnEnd: TurnEndDecision(completeProbability: 1.0, isComplete: true, reason: "push-to-talk key released")
        )
        await onRevision(transcript.asTranscriptRevision)
        await onEndUtterance(uid, "push_to_talk_release")
        return transcript
    }

    /// Cancel an in-flight push-to-talk hold without emitting a final transcript.
    public func cancel(reason: String) async {
        held = false
        startedAt = nil
        carryOver = nil
        let uid = assembler.utteranceId
        _ = assembler.close()
        await onEndUtterance(uid, reason)
    }
}
