import AVFoundation
import Foundation
import JevCore
import os

/// Abstraction over PCM audio input so speech providers run identically on live microphones
/// (future interactive use) and recorded audio fixtures (offline tests and CI, with no
/// microphone permission or live audio capture).
public protocol AudioBufferSource: AnyObject, Sendable {
    var levels: AsyncStream<AudioLevel> { get }
    var muted: Bool { get set }
    func start(onBuffer: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void) throws
    func stop()
}

extension AudioInput: AudioBufferSource {}

/// Streams PCM buffers from a recorded audio file (`AVAudioFile`: WAV, CAF, AIFF, M4A) in
/// bounded chunks without touching `AVAudioEngine` or microphone permissions.
public final class RecordedAudioSource: AudioBufferSource, @unchecked Sendable {
    public let fileURL: URL
    public let chunkFrameCount: AVAudioFrameCount
    public let trailingSilenceSeconds: Double
    public let chunkDelayMs: Int
    public let levels: AsyncStream<AudioLevel>

    private let levelCont: AsyncStream<AudioLevel>.Continuation
    private let mutedFlag = OSAllocatedUnfairLock(initialState: false)

    private struct State {
        var running = false
        var stopped = false
        var finished = false
        var peakRMS: Float = 0
        var task: Task<Void, Never>?
        var waiters: [CheckedContinuation<Void, Never>] = []
    }
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    /// Highest unmuted RMS level observed across all delivered PCM buffers so far.
    public var peakRMS: Float { state.withLockUnchecked { $0.peakRMS } }

    public var muted: Bool {
        get { mutedFlag.withLock { $0 } }
        set { mutedFlag.withLock { $0 = newValue } }
    }

    public init(
        fileURL: URL,
        chunkFrameCount: AVAudioFrameCount = 4096,
        trailingSilenceSeconds: Double = 0.6,
        chunkDelayMs: Int = 0
    ) {
        self.fileURL = fileURL
        self.chunkFrameCount = max(256, chunkFrameCount)
        self.trailingSilenceSeconds = max(0, trailingSilenceSeconds)
        self.chunkDelayMs = max(0, chunkDelayMs)
        (levels, levelCont) = AsyncStream<AudioLevel>.makeStream(bufferingPolicy: .bufferingNewest(512))
    }

    /// Validates that `fileURL` can be opened and begins streaming bounded PCM chunks.
    public func start(onBuffer: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void) throws {
        // Validate eagerly so bad paths or corrupt files throw synchronously.
        let probe = try AVAudioFile(forReading: fileURL)
        guard probe.processingFormat.sampleRate > 0, probe.processingFormat.channelCount > 0 else {
            throw AudioInputError.conversionFailed
        }

        let alreadyRunning = state.withLockUnchecked { s -> Bool in
            if s.running { return true }
            s.running = true
            s.stopped = false
            s.finished = false
            s.peakRMS = 0
            return false
        }
        guard !alreadyRunning else { return }

        let url = fileURL
        let chunkFrames = chunkFrameCount
        let silenceSeconds = trailingSilenceSeconds
        let delayMs = chunkDelayMs

        let task = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            defer { self.markFinished() }
            guard let file = try? AVAudioFile(forReading: url) else { return }
            let format = file.processingFormat
            let rate = format.sampleRate
            var samplePos: Int64 = 0

            while !Task.isCancelled && !self.isStopped {
                let remaining = file.length - file.framePosition
                guard remaining > 0 else { break }
                let toRead = AVAudioFrameCount(min(Int64(chunkFrames), remaining))
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: toRead) else { break }
                do {
                    try file.read(into: buffer, frameCount: toRead)
                } catch {
                    break
                }
                guard buffer.frameLength > 0 else { break }
                self.deliver(buffer: buffer, samplePos: samplePos, sampleRate: rate, onBuffer: onBuffer)
                samplePos += Int64(buffer.frameLength)
                if delayMs > 0 { try? await Task.sleep(for: .milliseconds(delayMs)) }
            }

            if silenceSeconds > 0 && !Task.isCancelled && !self.isStopped {
                var silenceRemaining = Int64((silenceSeconds * rate).rounded(.up))
                while silenceRemaining > 0 && !Task.isCancelled && !self.isStopped {
                    let count = AVAudioFrameCount(min(Int64(chunkFrames), silenceRemaining))
                    guard let silent = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count) else { break }
                    silent.frameLength = count
                    if let channels = silent.floatChannelData {
                        for ch in 0..<Int(format.channelCount) {
                            channels[ch].initialize(repeating: 0, count: Int(count))
                        }
                    }
                    self.deliver(buffer: silent, samplePos: samplePos, sampleRate: rate, onBuffer: onBuffer)
                    samplePos += Int64(count)
                    silenceRemaining -= Int64(count)
                    if delayMs > 0 { try? await Task.sleep(for: .milliseconds(delayMs)) }
                }
            }
        }
        state.withLockUnchecked { $0.task = task }
    }

    public func stop() {
        let task = state.withLockUnchecked { s -> Task<Void, Never>? in
            s.stopped = true
            s.running = false
            return s.task
        }
        task?.cancel()
        markFinished()
    }

    /// Suspends until every frame of the recorded file (plus trailing silence) has been delivered,
    /// or `stop()` is called.
    public func waitUntilFinished() async {
        await withCheckedContinuation { cont in
            let alreadyDone = state.withLockUnchecked { s -> Bool in
                if s.finished { return true }
                s.waiters.append(cont)
                return false
            }
            if alreadyDone { cont.resume() }
        }
    }

    private var isStopped: Bool {
        state.withLockUnchecked { $0.stopped }
    }

    private func deliver(
        buffer: AVAudioPCMBuffer,
        samplePos: Int64,
        sampleRate: Double,
        onBuffer: @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void
    ) {
        let ts = Double(samplePos) / max(sampleRate, 1.0)
        if muted {
            levelCont.yield(AudioLevel(at: ts, rms: 0))
            return
        }
        let rms = AudioInput.rms(buffer)
        state.withLockUnchecked { s in
            if rms > s.peakRMS { s.peakRMS = rms }
        }
        levelCont.yield(AudioLevel(at: ts, rms: rms))
        onBuffer(buffer, AVAudioTime(sampleTime: samplePos, atRate: sampleRate))
    }

    private func markFinished() {
        let waiters = state.withLockUnchecked { s -> [CheckedContinuation<Void, Never>] in
            s.running = false
            s.finished = true
            let w = s.waiters
            s.waiters = []
            return w
        }
        levelCont.finish()
        for w in waiters { w.resume() }
    }
}

/// Minimal WAV fixture helper built purely on AVFoundation (no third-party packages).
public enum AudioFixtureWriter {
    public static func writePCM16MonoWAV(samples: [Float], sampleRate: Double = 16_000, to url: URL) throws {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false) else {
            throw AudioInputError.conversionFailed
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(max(1, samples.count))) else {
            throw AudioInputError.conversionFailed
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        if let ch = buffer.floatChannelData?[0] {
            for i in 0..<samples.count { ch[i] = max(-1.0, min(1.0, samples[i])) }
        }
        if !samples.isEmpty {
            try file.write(from: buffer)
        }
    }
}
