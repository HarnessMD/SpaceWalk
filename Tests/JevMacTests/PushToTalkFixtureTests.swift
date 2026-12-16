import AVFoundation
import Foundation
import JevCore
import JevMac
import Testing
import os

@Suite struct PushToTalkFixtureTests {
    private static var audioFixturesDir: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // JevMacTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
            .appending(path: "fixtures/audio")
    }

    @Test func recordedAudioSourceStreamsCommittedWAVFixturesWithoutMicrophone() async throws {
        let silenceURL = Self.audioFixturesDir.appending(path: "silence-1s.wav")
        let silenceSource = RecordedAudioSource(fileURL: silenceURL, chunkFrameCount: 2048, trailingSilenceSeconds: 0)
        let silenceFrames = OSAllocatedUnfairLock(initialState: 0)

        let levelsTask = Task { () -> [AudioLevel] in
            var out: [AudioLevel] = []
            for await l in silenceSource.levels { out.append(l) }
            return out
        }
        try silenceSource.start { buffer, _ in
            let n = Int(buffer.frameLength)
            silenceFrames.withLock { $0 += n }
        }
        await silenceSource.waitUntilFinished()
        let silenceLevels = await levelsTask.value

        #expect(silenceFrames.withLock { $0 } == 16_000)
        #expect(!silenceLevels.isEmpty)
        #expect((silenceLevels.map(\.rms).max() ?? 1) < 0.001)

        let burstURL = Self.audioFixturesDir.appending(path: "speech-burst-cadence.wav")
        let burstSource = RecordedAudioSource(fileURL: burstURL, chunkFrameCount: 2048, trailingSilenceSeconds: 0)
        let burstFrames = OSAllocatedUnfairLock(initialState: 0)

        let burstLevelsTask = Task { () -> [AudioLevel] in
            var out: [AudioLevel] = []
            for await l in burstSource.levels { out.append(l) }
            return out
        }
        try burstSource.start { buffer, _ in
            let n = Int(buffer.frameLength)
            burstFrames.withLock { $0 += n }
        }
        await burstSource.waitUntilFinished()
        let burstLevels = await burstLevelsTask.value

        #expect(burstFrames.withLock { $0 } == 48_000)
        #expect((burstLevels.map(\.rms).max() ?? 0) > 0.1, "speech-band burst must produce loud RMS")
        #expect(burstLevels.contains { $0.rms < 0.001 }, "silent gaps must produce near-zero RMS")
    }

    @Test func pushToTalkSessionProducesTranscriptFromRecordedFixtureViaProvider() async throws {
        let burstURL = Self.audioFixturesDir.appending(path: "speech-burst-cadence.wav")
        // The words come with the second chunk and the first loud one is the fourth: with a gap between
        // chunks they are always handled before anything loud was heard.
        let audio = RecordedAudioSource(fileURL: burstURL, chunkFrameCount: 2048, trailingSilenceSeconds: 0.2, chunkDelayMs: 5)
        let provider = ScriptedFixtureSpeechProvider(
            audio: audio,
            emissions: [
                ("Open the", false),
                ("Open the Notes app", true),
            ]
        )
        let recorder = TranscriptRevisionRecorder()
        let session = PushToTalkSession(
            provider: provider,
            onRevision: { await recorder.record($0) },
            onEndUtterance: { id, reason in await recorder.recordEnd(id: id, reason: reason) }
        )

        let final = try await session.runRecordedHold(audio: audio)
        #expect(provider.receivedBufferCount > 0)
        #expect(final?.rawText == "Open the Notes app")
        #expect(final?.isFinal == true)
        #expect(final?.mode == .pushToTalk)
        #expect(final?.addressee?.forMe == true)
        #expect(await recorder.finalRevisions == [try #require(final).asTranscriptRevision])
    }

    @Test func wordsHeardInASilentRecordingAreDropped() async throws {
        let audio = RecordedAudioSource(fileURL: Self.audioFixturesDir.appending(path: "silence-1s.wav"), chunkFrameCount: 2048, trailingSilenceSeconds: 0)
        let session = PushToTalkSession(provider: ScriptedFixtureSpeechProvider(audio: audio, emissions: [("Thank you", true)]))
        #expect(try await session.runRecordedHold(audio: audio)?.rawText.isEmpty ?? true)
    }

    @Test func speechAnalyzerPushToTalkTranscribesRecordedFixturesOrRefusesSilentDownload() async throws {
        let dictStatus = await SpeechTranscriberProvider.dictationAssetStatus()
        let transStatus = await SpeechTranscriberProvider.assetStatus()

        let module: SpeechTranscriberProvider.Module? =
            dictStatus.installed ? .dictation : (transStatus.installed ? .transcriber(fast: false) : nil)

        guard let module else {
            // Headless environment without pre-installed Apple speech assets:
            // verify allowModelDownload=false refuses cleanly without downloading weights.
            let silenceURL = Self.audioFixturesDir.appending(path: "silence-1s.wav")
            do {
                _ = try await PushToTalkSession.transcribeRecordedFile(
                    url: silenceURL,
                    module: .dictation,
                    allowModelDownload: false
                )
                Issue.record("expected SpeechProviderError.assetMissing when en-US asset is not installed")
            } catch SpeechProviderError.assetMissing {
                // Expected safe refusal.
            } catch SpeechProviderError.unavailable {
                // Also acceptable if locale is unsupported on the runner image.
            }
            return
        }

        // Real Apple SpeechAnalyzer push-to-talk on recorded spoken WAV fixtures (no live mic).
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "spacewalk-ptt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cases: [(name: String, phrase: String, keywords: [String])] = [
            ("ptt-open-notes", "Open the Notes app", ["open", "notes"]),
            ("ptt-scroll-down", "Scroll down", ["scroll", "down"]),
        ]

        for c in cases {
            let wavURL = tempDir.appending(path: "\(c.name).wav")
            let synthesized = try Self.synthesizeSpeechWAV(phrase: c.phrase, to: wavURL)
            guard synthesized else { continue }

            let recorder = TranscriptRevisionRecorder()
            let final = try await PushToTalkSession.transcribeRecordedFile(
                url: wavURL,
                module: module,
                allowModelDownload: false,
                trailingSilenceSeconds: 0.8,
                onRevision: { await recorder.record($0) }
            )
            let raw = final?.rawText ?? ""
            let normalized = Transcript.normalize(raw)
            #expect(final?.isFinal == true, "push-to-talk release must emit a final transcript for '\(c.phrase)'")
            #expect(final?.mode == .pushToTalk)
            #expect(final?.addressee?.forMe == true)
            for kw in c.keywords {
                #expect(normalized.contains(kw), "expected '\(kw)' in SpeechAnalyzer transcript '\(raw)'")
            }
            #expect(await recorder.finalRevisions.count == 1)
        }

        // Silence fixture must not hallucinate a command.
        let silenceResult = try await PushToTalkSession.transcribeRecordedFile(
            url: Self.audioFixturesDir.appending(path: "silence-1s.wav"),
            module: module,
            allowModelDownload: false,
            trailingSilenceSeconds: 0.4
        )
        let silenceText = silenceResult?.rawText.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        #expect(silenceText.isEmpty)
    }

    private static func synthesizeSpeechWAV(phrase: String, to wavURL: URL) throws -> Bool {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/say"),
              FileManager.default.isExecutableFile(atPath: "/usr/bin/afconvert") else {
            return false
        }
        let aiffURL = wavURL.deletingPathExtension().appendingPathExtension("aiff")
        defer { try? FileManager.default.removeItem(at: aiffURL) }

        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-o", aiffURL.path, phrase]
        try say.run()
        say.waitUntilExit()
        guard say.terminationStatus == 0 else { return false }

        let conv = Process()
        conv.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
        conv.arguments = ["-f", "WAVE", "-d", "LEI16@16000", "-c", "1", aiffURL.path, wavURL.path]
        try conv.run()
        conv.waitUntilExit()
        return conv.terminationStatus == 0
    }
}

/// Deterministic `SpeechProvider` backed by a real `AudioBufferSource` for offline fixture tests.
private final class ScriptedFixtureSpeechProvider: SpeechProvider, @unchecked Sendable {
    let name = "ScriptedFixtureSpeechProvider"
    let events: AsyncStream<SpeechEvent>

    private let cont: AsyncStream<SpeechEvent>.Continuation
    private let audio: any AudioBufferSource
    private let emissions: [(String, Bool)]
    private let state = OSAllocatedUnfairLock(initialState: (buffers: 0, emitted: false, stopped: false))

    var receivedBufferCount: Int { state.withLock { $0.buffers } }

    init(audio: any AudioBufferSource, emissions: [(String, Bool)]) {
        self.audio = audio
        self.emissions = emissions
        (events, cont) = AsyncStream<SpeechEvent>.makeStream(bufferingPolicy: .unbounded)
    }

    func start() async throws {
        try audio.start { [weak self] _, _ in
            guard let self else { return }
            let shouldEmit = self.state.withLock { s -> Bool in
                s.buffers += 1
                if !s.emitted && s.buffers >= 2 {
                    s.emitted = true
                    return true
                }
                return false
            }
            if shouldEmit {
                var seg = 0
                for (text, isFinal) in self.emissions {
                    let ev = TranscriptEvent(
                        at: Mono.now(),
                        segment: seg,
                        committedText: isFinal ? text : "",
                        volatileText: isFinal ? "" : text,
                        isFinal: isFinal,
                        segmentText: text
                    )
                    if isFinal { seg += 1 }
                    self.cont.yield(.transcript(ev))
                }
            }
        }
    }

    func commitSegment() async {}

    func stop() async {
        let already = state.withLock { s -> Bool in
            let a = s.stopped
            s.stopped = true
            return a
        }
        guard !already else { return }
        audio.stop()
        cont.finish()
    }
}
