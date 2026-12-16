import Foundation
import JevCore

/// Runs push-to-talk speech recognition over a `SpeechProvider` and bridges emitted
/// transcripts onto the single core `TranscriptRevision` seam (`asTranscriptRevision`).
///
/// Runs identically offline on recorded audio fixtures (`RecordedAudioSource`, no live
/// microphone) and interactively when a live source is later wired.
public final class PushToTalkSession: Sendable {
    public let provider: any SpeechProvider
    public let pipeline: PushToTalkPipeline

    public init(provider: any SpeechProvider, pipeline: PushToTalkPipeline) {
        self.provider = provider
        self.pipeline = pipeline
    }

    public convenience init(
        provider: any SpeechProvider,
        config: VoiceModeConfig = VoiceModeConfig(),
        onRevision: @escaping PushToTalkPipeline.RevisionHandler = { _ in },
        onEndUtterance: @escaping PushToTalkPipeline.UtteranceEndHandler = { _, _ in }
    ) {
        self.init(
            provider: provider,
            pipeline: PushToTalkPipeline(config: config, onRevision: onRevision, onEndUtterance: onEndUtterance)
        )
    }

    /// Runs a single push-to-talk hold over a recorded audio fixture from start to release.
    ///
    /// Never opens a microphone and never sleeps on arbitrary wall-clock heuristics: opens the
    /// PTT gate, starts recognition, streams the fixture until EOF + trailing silence, finalizes
    /// the recognizer, drains every transcript event, and closes the hold. If the recording's
    /// peak RMS stays below `minSpeechRMS`, recognizer silence hallucinations (for example
    /// `DictationTranscriber` emitting a phantom word on all-zero buffers) are suppressed.
    public func runRecordedHold(
        audio: RecordedAudioSource,
        commitBeforeStop: Bool = false,
        minSpeechRMS: Float = 0.001
    ) async throws -> VoiceTranscript? {
        await pipeline.pressBegan(at: Mono.now())
        do {
            try await provider.start()
        } catch {
            await pipeline.cancel(reason: "provider_start_failed")
            throw error
        }

        let events = provider.events
        let pipe = pipeline
        let consumer = Task {
            // Words can be handled before the first loud chunk is read. They are kept until then, and
            // dropped only if the whole recording stays silent.
            var early: [TranscriptEvent] = []
            func passOn() async {
                guard minSpeechRMS <= 0 || audio.peakRMS >= minSpeechRMS else { return }
                for t in early { await pipe.ingest(segmentText: t.segmentText, isFinal: t.isFinal, at: t.at) }
                early = []
            }
            for await ev in events {
                if case .transcript(let t) = ev { early.append(t); await passOn() }
            }
            await passOn()
        }

        await audio.waitUntilFinished()
        if commitBeforeStop {
            await provider.commitSegment()
        }
        await provider.stop()
        await consumer.value
        return await pipeline.pressEnded(at: Mono.now())
    }

    /// Convenience entrypoint for Apple `SpeechAnalyzer` push-to-talk over a recorded audio file.
    /// Defaults to `allowModelDownload = false` so tests never trigger silent OS model downloads.
    public static func transcribeRecordedFile(
        url: URL,
        locale: Locale = Locale(identifier: "en-US"),
        module: SpeechTranscriberProvider.Module = .dictation,
        allowModelDownload: Bool = false,
        trailingSilenceSeconds: Double = 0.6,
        minSpeechRMS: Float = 0.001,
        onRevision: @escaping PushToTalkPipeline.RevisionHandler = { _ in },
        onEndUtterance: @escaping PushToTalkPipeline.UtteranceEndHandler = { _, _ in }
    ) async throws -> VoiceTranscript? {
        let audio = RecordedAudioSource(fileURL: url, trailingSilenceSeconds: trailingSilenceSeconds)
        let provider = SpeechTranscriberProvider(
            audio: audio,
            locale: locale,
            module: module,
            allowModelDownload: allowModelDownload
        )
        let session = PushToTalkSession(provider: provider, onRevision: onRevision, onEndUtterance: onEndUtterance)
        return try await session.runRecordedHold(audio: audio, minSpeechRMS: minSpeechRMS)
    }
}
