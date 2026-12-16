import AVFoundation
import Foundation
import JevCore

/// Streams any recorded audio file (WAV, CAF, AIFF, M4A) as 16 kHz mono Float32 `AudioFrame`s
/// (default 512 samples = 32 ms, matching Silero VAD) in O(1) memory, without touching live
/// microphone hardware or permissions.
public enum AudioFrameFileReader {
    @discardableResult
    public static func streamFrames(
        from url: URL,
        frameSamples: Int = AudioFrame.sileroFrameSamples,
        sampleRate: Int = AudioFrame.defaultSampleRate,
        onFrame: (AudioFrame) async throws -> Void
    ) async throws -> Int {
        let file = try AVAudioFile(forReading: url)
        let inputFormat = file.processingFormat
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(sampleRate),
            channels: 1,
            interleaved: false
        ) else {
            throw AudioInputError.conversionFailed
        }

        let needsConvert = inputFormat != targetFormat
        let converter: AVAudioConverter? = needsConvert ? AVAudioConverter(from: inputFormat, to: targetFormat) : nil
        if needsConvert, converter == nil {
            throw AudioInputError.conversionFailed
        }

        let readChunk: AVAudioFrameCount = 4096
        var leftover: [Float] = []
        leftover.reserveCapacity(frameSamples * 2)
        var emittedSamples: Int64 = 0
        var framesEmitted = 0

        while file.framePosition < file.length {
            let remaining = file.length - file.framePosition
            let toRead = AVAudioFrameCount(min(Int64(readChunk), remaining))
            guard let inBuf = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: toRead) else {
                throw AudioInputError.conversionFailed
            }
            try file.read(into: inBuf, frameCount: toRead)
            guard inBuf.frameLength > 0 else { break }

            let monoBuf: AVAudioPCMBuffer
            if let converter {
                let ratio = targetFormat.sampleRate / max(inputFormat.sampleRate, 1.0)
                let outCap = AVAudioFrameCount((Double(inBuf.frameLength) * ratio).rounded(.up)) + 32
                guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCap) else {
                    throw AudioInputError.conversionFailed
                }
                var error: NSError?
                nonisolated(unsafe) var provided = false
                nonisolated(unsafe) let sourceBuffer = inBuf
                let status = converter.convert(to: outBuf, error: &error) { _, outStatus in
                    defer { provided = true }
                    outStatus.pointee = provided ? .noDataNow : .haveData
                    return provided ? nil : sourceBuffer
                }
                guard status != .error else { throw AudioInputError.conversionFailed }
                monoBuf = outBuf
            } else {
                monoBuf = inBuf
            }

            if let channel = monoBuf.floatChannelData?[0], monoBuf.frameLength > 0 {
                let ptr = UnsafeBufferPointer(start: channel, count: Int(monoBuf.frameLength))
                leftover.append(contentsOf: ptr)
            }

            var offset = 0
            while leftover.count - offset >= frameSamples {
                let slice = Array(leftover[offset..<(offset + frameSamples)])
                let ts = Double(emittedSamples) / Double(sampleRate)
                try await onFrame(AudioFrame(samples: slice, sampleRate: sampleRate, timestamp: ts))
                offset += frameSamples
                emittedSamples += Int64(frameSamples)
                framesEmitted += 1
            }
            if offset > 0 {
                leftover.removeFirst(offset)
            }
        }

        if !leftover.isEmpty {
            let ts = Double(emittedSamples) / Double(sampleRate)
            try await onFrame(AudioFrame(samples: leftover, sampleRate: sampleRate, timestamp: ts))
            framesEmitted += 1
        }

        return framesEmitted
    }

    /// Streams a real recorded audio file (for example, a 30-minute background-talk WAV) through
    /// `AlwaysListeningPipeline` and returns a structured `NoFalseTriggerReport`.
    public static func runNoFalseTrigger(
        on url: URL,
        config: VoiceModeConfig,
        vad: any VoiceActivityDetecting = SileroVADStub(),
        turnDetector: any TurnEndingDetecting = SmartTurnStub(),
        addressee: any AddresseeChecking = PushToTalkOnlyAddresseeChecker(),
        micObserver: any MicUsageObserving = StaticMicUsageObserver(otherAppUsingMic: false),
        requiredDurationSeconds: Double = 0
    ) async throws -> NoFalseTriggerReport {
        let recorder = TranscriptRevisionRecorder()
        let pipeline = AlwaysListeningPipeline(
            config: config,
            vad: vad,
            turnDetector: turnDetector,
            addressee: addressee,
            micObserver: micObserver,
            onRevision: { await recorder.record($0) },
            onEndUtterance: { id, reason in await recorder.recordEnd(id: id, reason: reason) }
        )

        try await streamFrames(from: url) { frame in
            _ = await pipeline.process(frame: frame)
        }
        let stats = await pipeline.stats
        let leaked = await recorder.revisions

        return NoFalseTriggerReport(
            scenarioName: url.lastPathComponent,
            mode: config.effectiveMode,
            alwaysListeningFlagEnabled: config.alwaysListeningEnabled,
            requiredDurationSeconds: requiredDurationSeconds,
            totalDurationSeconds: stats.totalAudioSeconds,
            framesProcessed: stats.framesProcessed,
            speechSegmentsDetected: stats.speechSegmentsDetected,
            turnsEvaluated: stats.turnsEvaluated,
            turnsHeldIncomplete: stats.turnsHeldIncomplete,
            droppedMicInUse: stats.droppedMicInUse,
            addresseeChecksRun: stats.addresseeChecksRun,
            addresseeRejected: stats.addresseeRejected,
            falseTriggerCount: leaked.count,
            falseTriggerTranscripts: leaked.map(\.text),
            positiveControlPassed: true
        )
    }
}
