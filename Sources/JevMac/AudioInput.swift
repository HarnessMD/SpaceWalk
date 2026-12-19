import AVFoundation
import Foundation
import JevCore
import os

public struct AudioLevel: Sendable, Codable, Equatable {
    public let at: TimeInterval
    public let rms: Float
    public init(at: TimeInterval, rms: Float) { self.at = at; self.rms = rms }
}

/// Owns the AVAudioEngine input tap. One consumer gets PCM buffers on the audio thread; RMS
/// levels go out on a stream so silence detection can combine audio activity with transcript
/// stability (plan 9.5).
public final class AudioInput: @unchecked Sendable {
    #if AUDIO_FEED
    private var feed: FolderAudio?
    public func useTestAudio(folder: URL, log: RunLog) throws {
        feed = try FolderAudio(folder: folder, log: log)
    }
    #endif
    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var running = false
    private var engineOn = false
    private var onBuffer: (@Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void)?
    private var wanted: @Sendable () -> Bool = { true }
    private let tapeFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(VoiceTape.rate), channels: 1, interleaved: true)
    private let tapeConverter = BufferConverter()
    private let levelContinuation: AsyncStream<AudioLevel>.Continuation
    public let levels: AsyncStream<AudioLevel>
    private let mutedFlag: OSAllocatedUnfairLock<Bool>

    /// While muted the tap drops its buffers and reports silence, so spoken feedback and other
    /// output from this process never reach the recognizer (plan Phase 3).
    public var muted: Bool {
        get { mutedFlag.withLock { $0 } }
        set { mutedFlag.withLock { $0 = newValue } }
    }

    public init(sharingMuteWith previous: AudioInput? = nil) {
        #if AUDIO_FEED
        feed = previous?.feed
        #endif
        mutedFlag = previous?.mutedFlag ?? OSAllocatedUnfairLock(initialState: false)
        (levels, levelContinuation) = AsyncStream<AudioLevel>.makeStream(bufferingPolicy: .bufferingNewest(256))
    }

    /// The input node's native format (what the tap delivers).
    public var inputFormat: AVAudioFormat {
        #if AUDIO_FEED
        if feed != nil { return AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)! }
        #endif
        return engine.inputNode.outputFormat(forBus: 0)
    }

    /// Hold-to-talk: the microphone itself is on only while `wanted` is true, so macOS shows it as off
    /// between holds. Call `sync()` after anything `wanted` reads has changed. It is asked under this
    /// class's lock, so of two callers the last one always sees the newest answer.
    public func onlyWhile(_ wanted: @escaping @Sendable () -> Bool) {
        lock.lock(); defer { lock.unlock() }
        self.wanted = wanted
    }

    public func sync() throws {
        lock.lock(); defer { lock.unlock() }
        guard running else { return }
        if wanted() { try turnOn() } else { turnOff() }
    }

    /// Starts delivering buffers. `onBuffer` runs on the audio thread; keep it cheap (convert and yield).
    public func start(onBuffer: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        guard !running else { return }
        self.onBuffer = onBuffer
        if wanted() { try turnOn() }
        running = true
    }

    private func turnOn() throws {
        guard !engineOn, let onBuffer else { return }
        #if AUDIO_FEED
        if let feed {
            feed.start { [levelContinuation, mutedFlag] buffer, when in
                if mutedFlag.withLock({ $0 }) { levelContinuation.yield(AudioLevel(at: Mono.now(), rms: 0)); return }
                levelContinuation.yield(AudioLevel(at: Mono.now(), rms: Self.rms(buffer)))
                onBuffer(buffer, when)
            }
            engineOn = true
            return
        }
        #endif
        let node = engine.inputNode
        let format = node.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw AudioInputError.noInputDevice
        }
        let cont = levelContinuation
        let muted = mutedFlag
        let tape = VoiceTape.microphone, tapeFormat = tapeFormat, tapeConverter = tapeConverter
        node.installTap(onBus: 0, bufferSize: 2048, format: format) { buffer, when in
            if muted.withLock({ $0 }) { cont.yield(AudioLevel(at: Mono.now(), rms: 0)); return }
            let rms = Self.rms(buffer)
            cont.yield(AudioLevel(at: Mono.now(), rms: rms))
            onBuffer(buffer, when)
            if tape.wants(), LiveBrainSettings.isOn, let tapeFormat, let pcm = try? tapeConverter.convert(buffer, to: tapeFormat), let data = pcm.int16ChannelData {
                tape.add(Data(bytes: data[0], count: Int(pcm.frameLength) * 2), loud: rms >= 0.01)
            }
        }
        engine.prepare()
        do { try engine.start() } catch { node.removeTap(onBus: 0); throw error }
        engineOn = true
    }

    private func turnOff() {
        guard engineOn else { return }
        #if AUDIO_FEED
        if let feed { feed.stop(); engineOn = false; return }
        #endif
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        engineOn = false
    }

    public func stop() {
        lock.lock(); defer { lock.unlock() }
        guard running else { return }
        turnOff()
        running = false
        levelContinuation.finish()
    }

    static func rms(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let data = buffer.floatChannelData, buffer.frameLength > 0 else { return 0 }
        let n = Int(buffer.frameLength)
        var sum: Float = 0
        let ch = data[0]
        for i in 0..<n { sum += ch[i] * ch[i] }
        return (sum / Float(n)).squareRoot()
    }
}

public enum AudioInputError: Error, CustomStringConvertible {
    case noInputDevice
    case conversionFailed
    public var description: String {
        switch self {
        case .noInputDevice: "no audio input device (or microphone access denied)"
        case .conversionFailed: "audio format conversion failed"
        }
    }
}

/// Sample-rate and layout conversion from the mic format to the analyzer's preferred format.
/// Ported from Apple's WWDC25 SpeechAnalyzer sample (BufferConverter).
final class BufferConverter: @unchecked Sendable {
    private var converter: AVAudioConverter?

    func convert(_ buffer: AVAudioPCMBuffer, to format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        let inputFormat = buffer.format
        guard inputFormat != format else { return buffer }
        if converter == nil || converter?.outputFormat != format || converter?.inputFormat != inputFormat {
            converter = AVAudioConverter(from: inputFormat, to: format)
            converter?.primeMethod = .none
        }
        guard let converter else { throw AudioInputError.conversionFailed }
        let ratio = converter.outputFormat.sampleRate / converter.inputFormat.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 8
        guard let out = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity) else {
            throw AudioInputError.conversionFailed
        }
        var error: NSError?
        nonisolated(unsafe) var consumed = false
        let status = converter.convert(to: out, error: &error) { _, statusPointer in
            defer { consumed = true }
            statusPointer.pointee = consumed ? .noDataNow : .haveData
            return consumed ? nil : buffer
        }
        guard status != .error else { throw AudioInputError.conversionFailed }
        return out
    }
}
