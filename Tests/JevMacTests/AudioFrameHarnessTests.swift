import Foundation
import JevCore
import JevMac
import Testing

@Suite struct AudioFrameHarnessTests {
    private static var audioFixturesDir: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "fixtures/audio")
    }

    @Test func audioFrameFileReaderStreamsCommittedBurstFixtureThroughAlwaysListeningWithZeroFalseTriggers() async throws {
        let burstURL = Self.audioFixturesDir.appending(path: "speech-burst-cadence.wav")
        let cfg = VoiceModeConfig(mode: .alwaysListening, alwaysListeningEnabled: true)
        let report = try await AudioFrameFileReader.runNoFalseTrigger(
            on: burstURL,
            config: cfg,
            vad: SileroVADStub(speechThreshold: 0.5, rmsReference: 0.04, hangoverFrames: 2),
            turnDetector: SmartTurnStub(),
            addressee: PushToTalkOnlyAddresseeChecker(),
            requiredDurationSeconds: 2.9
        )

        #expect(report.totalDurationSeconds >= 2.99)
        #expect(report.framesProcessed == 94) // 48,000 samples / 512 = 93 full + 1 tail frame
        #expect(report.speechSegmentsDetected == 2, "two synthetic bursts in speech-burst-cadence.wav")
        #expect(report.falseTriggerCount == 0)
        #expect(report.passed == true)
    }

    @Test func audioFrameFileReaderResamples44100HzWAVTo16kHzSileroFrames() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "spacewalk-resample-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let wavURL = tempDir.appending(path: "tone-44k.wav")
        let oneSecond44k = AudioFrame.tone(amplitude: 0.2, frequencyHz: 300, sampleCount: 44_100, sampleRate: 44_100, timestamp: 0).samples
        try AudioFixtureWriter.writePCM16MonoWAV(samples: oneSecond44k, sampleRate: 44_100, to: wavURL)

        var collectedRates: Set<Int> = []
        var totalSamples = 0
        let frameCount = try await AudioFrameFileReader.streamFrames(from: wavURL) { frame in
            collectedRates.insert(frame.sampleRate)
            totalSamples += frame.samples.count
        }

        #expect(collectedRates == [16_000])
        #expect(frameCount >= 30 && frameCount <= 33, "1 s at 16 kHz / 512 samples ≈ 31.25 frames")
        #expect(abs(totalSamples - 16_000) <= 256)
    }
}
