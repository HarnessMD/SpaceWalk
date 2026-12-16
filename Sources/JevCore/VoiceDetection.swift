import Foundation

// Protocols and weightless stubs for Silero VAD and Smart Turn v3.2.
// No model weights are downloaded or bundled in Phase 4; each descriptor records the upstream
// repository, permissive licence, and published model size from research/09 and research/10.

// MARK: - Audio frame

/// One mono PCM audio frame (typically 512 samples = 32 ms at 16 kHz, matching Silero VAD).
public struct AudioFrame: Sendable, Equatable {
    public static let defaultSampleRate = 16_000
    public static let sileroFrameSamples = 512   // 32 ms at 16 kHz

    public var samples: [Float]
    public var sampleRate: Int
    public var timestamp: TimeInterval

    public init(samples: [Float], sampleRate: Int = AudioFrame.defaultSampleRate, timestamp: TimeInterval) {
        self.samples = samples
        self.sampleRate = sampleRate
        self.timestamp = timestamp
    }

    public var duration: TimeInterval {
        guard sampleRate > 0 else { return 0 }
        return Double(samples.count) / Double(sampleRate)
    }

    public var rms: Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for s in samples { sum += s * s }
        return (sum / Float(samples.count)).squareRoot()
    }

    public static func silence(
        sampleCount: Int = sileroFrameSamples,
        sampleRate: Int = defaultSampleRate,
        timestamp: TimeInterval
    ) -> AudioFrame {
        AudioFrame(samples: Array(repeating: 0, count: sampleCount), sampleRate: sampleRate, timestamp: timestamp)
    }

    /// Deterministic sine-wave frame useful for fixture tests and synthetic speech-energy bursts.
    public static func tone(
        amplitude: Float,
        frequencyHz: Double = 300,
        sampleCount: Int = sileroFrameSamples,
        sampleRate: Int = defaultSampleRate,
        timestamp: TimeInterval
    ) -> AudioFrame {
        guard sampleCount > 0, sampleRate > 0 else {
            return AudioFrame(samples: [], sampleRate: sampleRate, timestamp: timestamp)
        }
        let step = 2.0 * Double.pi * frequencyHz / Double(sampleRate)
        let pcm = (0..<sampleCount).map { i in amplitude * Float(sin(step * Double(i))) }
        return AudioFrame(samples: pcm, sampleRate: sampleRate, timestamp: timestamp)
    }
}

// MARK: - Model descriptors (licences & sizes; no weights downloaded)

/// Licence and size metadata for an optional local voice model stubbed behind a protocol.
public struct VoiceModelDescriptor: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var upstreamURL: String
    public var license: String
    public var weightFile: String
    public var weightSizeMB: Double
    public var alternateWeightNote: String?
    public var estimatedRAMMB: String
    public var typicalLatencyMs: String
    public var downloaded: Bool
    public var notes: String

    public init(
        id: String,
        name: String,
        upstreamURL: String,
        license: String,
        weightFile: String,
        weightSizeMB: Double,
        alternateWeightNote: String? = nil,
        estimatedRAMMB: String,
        typicalLatencyMs: String,
        downloaded: Bool,
        notes: String
    ) {
        self.id = id
        self.name = name
        self.upstreamURL = upstreamURL
        self.license = license
        self.weightFile = weightFile
        self.weightSizeMB = weightSizeMB
        self.alternateWeightNote = alternateWeightNote
        self.estimatedRAMMB = estimatedRAMMB
        self.typicalLatencyMs = typicalLatencyMs
        self.downloaded = downloaded
        self.notes = notes
    }

    /// Silero VAD (`snakers4/silero-vad`, MIT). Published sizes from `research/09-local-stack.md`:
    /// `silero_vad.onnx` = 2.20 MB (`silero_vad_16k_op15.onnx` = 1.25 MB); ~2-15 MB RAM; <1 ms/32 ms frame.
    public static let sileroVAD = VoiceModelDescriptor(
        id: "silero-vad",
        name: "Silero VAD",
        upstreamURL: "https://github.com/snakers4/silero-vad",
        license: "MIT",
        weightFile: "silero_vad.onnx",
        weightSizeMB: 2.20,
        alternateWeightNote: "silero_vad_16k_op15.onnx = 1.25 MB",
        estimatedRAMMB: "2-15 MB",
        typicalLatencyMs: "<1 ms per 32 ms frame (512 samples @ 16 kHz)",
        downloaded: false,
        notes: "Stubbed behind VoiceActivityDetecting; no ONNX weights downloaded in Phase 4."
    )

    /// Smart Turn v3.2 (`pipecat-ai/smart-turn`, BSD-2-Clause). Published sizes from `research/09-local-stack.md`:
    /// int8 CPU ONNX = 8 MB (fp32 = 32 MB); ~8-20 MB RAM; ~10 ms on CPU across 23 languages.
    public static let smartTurnV32 = VoiceModelDescriptor(
        id: "smart-turn-v3.2",
        name: "Smart Turn v3.2",
        upstreamURL: "https://github.com/pipecat-ai/smart-turn",
        license: "BSD-2-Clause",
        weightFile: "smart-turn-v3.2-cpu.onnx",
        weightSizeMB: 8.0,
        alternateWeightNote: "fp32 variant = 32 MB; int8 CPU variant = 8 MB",
        estimatedRAMMB: "8-20 MB",
        typicalLatencyMs: "~10 ms on CPU (invoked only on VAD silence gaps; 23 languages)",
        downloaded: false,
        notes: "Stubbed behind TurnEndingDetecting; no ONNX weights downloaded in Phase 4."
    )
}

// MARK: - Voice Activity Detection (Silero VAD protocol + weightless stub)

public struct VADDecision: Codable, Sendable, Equatable {
    public var probability: Double
    public var isSpeech: Bool
    public var timestamp: TimeInterval

    public init(probability: Double, isSpeech: Bool, timestamp: TimeInterval) {
        self.probability = min(max(probability, 0.0), 1.0)
        self.isSpeech = isSpeech
        self.timestamp = timestamp
    }
}

/// Frame-level voice activity detector protocol (target runtime: Silero VAD).
public protocol VoiceActivityDetecting: Sendable {
    var modelDescriptor: VoiceModelDescriptor { get }
    func process(frame: AudioFrame) async -> VADDecision
    func reset() async
}

/// Weightless Silero VAD stub for fixture testing and always-listening development.
///
/// Uses RMS energy with hysteresis (speech onset + hangover frames) or an injected scorer so
/// tests stay deterministic without downloading `silero_vad.onnx` (MIT, 2.20 MB).
public actor SileroVADStub: VoiceActivityDetecting {
    public nonisolated let modelDescriptor: VoiceModelDescriptor = .sileroVAD
    public nonisolated let speechThreshold: Double
    public nonisolated let hangoverFrames: Int

    private let scorer: (@Sendable (AudioFrame) -> Double)?
    private var speaking = false
    private var trailingSilentFrames = 0

    public init(
        speechThreshold: Double = 0.5,
        rmsReference: Float = 0.04,
        hangoverFrames: Int = 4,
        scorer: (@Sendable (AudioFrame) -> Double)? = nil
    ) {
        self.speechThreshold = min(max(speechThreshold, 0.0), 1.0)
        self.hangoverFrames = max(0, hangoverFrames)
        if let scorer {
            self.scorer = scorer
        } else {
            let ref = max(rmsReference, 0.0001)
            self.scorer = { frame in
                let ratio = Double(frame.rms / ref)
                return min(max(ratio, 0.0), 1.0)
            }
        }
    }

    public func process(frame: AudioFrame) async -> VADDecision {
        let rawProb = min(max(scorer?(frame) ?? 0.0, 0.0), 1.0)
        if rawProb >= speechThreshold {
            speaking = true
            trailingSilentFrames = 0
            return VADDecision(probability: rawProb, isSpeech: true, timestamp: frame.timestamp)
        }
        if speaking {
            trailingSilentFrames += 1
            if trailingSilentFrames <= hangoverFrames {
                return VADDecision(probability: rawProb, isSpeech: true, timestamp: frame.timestamp)
            }
            speaking = false
            trailingSilentFrames = 0
        }
        return VADDecision(probability: rawProb, isSpeech: false, timestamp: frame.timestamp)
    }

    public func reset() async {
        speaking = false
        trailingSilentFrames = 0
    }
}

// MARK: - End-of-Turn Detection (Smart Turn protocol + weightless stub)

public struct TurnEndInput: Codable, Sendable, Equatable {
    public var transcript: String
    public var silenceMs: Double
    public var speechDurationMs: Double
    public var audioFramesCount: Int
    /// Recent 16 kHz mono PCM samples for audio-native end-of-turn models (Smart Turn v3.2).
    /// Optional/empty when running text/silence-only stubs or replaying compact logs.
    public var audioSamples: [Float]

    public init(
        transcript: String,
        silenceMs: Double,
        speechDurationMs: Double,
        audioFramesCount: Int,
        audioSamples: [Float] = []
    ) {
        self.transcript = transcript
        self.silenceMs = silenceMs
        self.speechDurationMs = speechDurationMs
        self.audioFramesCount = audioFramesCount
        self.audioSamples = audioSamples
    }

    enum CodingKeys: String, CodingKey {
        case transcript, silenceMs, speechDurationMs, audioFramesCount, audioSamples
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        transcript = try c.decode(String.self, forKey: .transcript)
        silenceMs = try c.decode(Double.self, forKey: .silenceMs)
        speechDurationMs = try c.decode(Double.self, forKey: .speechDurationMs)
        audioFramesCount = try c.decode(Int.self, forKey: .audioFramesCount)
        audioSamples = try c.decodeIfPresent([Float].self, forKey: .audioSamples) ?? []
    }

    /// Intentionally omits `audioSamples` when encoding so raw microphone PCM audio never
    /// serializes into run logs or fixture files on disk.
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(transcript, forKey: .transcript)
        try c.encode(silenceMs, forKey: .silenceMs)
        try c.encode(speechDurationMs, forKey: .speechDurationMs)
        try c.encode(audioFramesCount, forKey: .audioFramesCount)
    }
}

public struct TurnEndDecision: Codable, Sendable, Equatable {
    public var completeProbability: Double
    public var isComplete: Bool
    public var reason: String

    public init(completeProbability: Double, isComplete: Bool, reason: String) {
        self.completeProbability = min(max(completeProbability, 0.0), 1.0)
        self.isComplete = isComplete
        self.reason = reason
    }
}

/// Semantic end-of-turn detector protocol (target runtime: Smart Turn v3.2).
///
/// Runs on VAD silence gaps to separate a mid-sentence pause ("Click the... uh... Export button")
/// from a completed turn.
public protocol TurnEndingDetecting: Sendable {
    var modelDescriptor: VoiceModelDescriptor { get }
    func evaluate(_ input: TurnEndInput) async -> TurnEndDecision
    func reset() async
}

/// Weightless Smart Turn v3.2 stub for fixture testing and always-listening development.
///
/// Requires silence to exceed `minSilenceMs`, extends patience when the trailing token looks
/// like a hesitation or open conjunction (up to `hesitationSilenceMs`), and avoids downloading
/// `smart-turn-v3.2-cpu.onnx` (BSD-2-Clause, 8 MB int8).
public actor SmartTurnStub: TurnEndingDetecting {
    public nonisolated let modelDescriptor: VoiceModelDescriptor = .smartTurnV32
    public nonisolated let minSilenceMs: Double
    public nonisolated let hesitationSilenceMs: Double
    public nonisolated let completionThreshold: Double

    private let evaluator: (@Sendable (TurnEndInput) -> TurnEndDecision)?

    private static let hesitationTailTokens: Set<String> = [
        "uh", "um", "er", "ah", "and", "or", "the", "a", "an", "to", "for", "of", "in", "on", "with", "then",
    ]

    public init(
        minSilenceMs: Double = 500,
        hesitationSilenceMs: Double = 1400,
        completionThreshold: Double = 0.65,
        evaluator: (@Sendable (TurnEndInput) -> TurnEndDecision)? = nil
    ) {
        self.minSilenceMs = max(0, minSilenceMs)
        self.hesitationSilenceMs = max(minSilenceMs, hesitationSilenceMs)
        self.completionThreshold = min(max(completionThreshold, 0.0), 1.0)
        self.evaluator = evaluator
    }

    public func evaluate(_ input: TurnEndInput) async -> TurnEndDecision {
        if let evaluator {
            return evaluator(input)
        }
        let trimmed = input.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return TurnEndDecision(completeProbability: 0.0, isComplete: false, reason: "empty transcript")
        }
        let trailingWord = Transcript.tokens(trimmed).last.map(Transcript.normalizeToken) ?? ""
        let trailingEllipsis = trimmed.hasSuffix("...") || trimmed.hasSuffix("…")
        let looksMidSentence = trailingEllipsis || Self.hesitationTailTokens.contains(trailingWord)
        let neededSilence = looksMidSentence ? hesitationSilenceMs : minSilenceMs

        if input.silenceMs < neededSilence {
            let ratio = neededSilence > 0 ? (input.silenceMs / neededSilence) * 0.5 : 0.0
            let reason = looksMidSentence ? "mid-sentence hesitation pause" : "silence shorter than turn threshold"
            return TurnEndDecision(completeProbability: ratio, isComplete: false, reason: reason)
        }

        let overshoot = neededSilence > 0 ? min(1.0, 0.7 + 0.3 * ((input.silenceMs - neededSilence) / max(neededSilence, 1.0))) : 1.0
        return TurnEndDecision(
            completeProbability: overshoot,
            isComplete: overshoot >= completionThreshold,
            reason: "turn complete after \(Int(input.silenceMs)) ms silence"
        )
    }

    public func reset() async {}
}
