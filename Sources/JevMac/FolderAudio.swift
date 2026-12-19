#if AUDIO_FEED
import AVFoundation
import Foundation
import JevCore

/// Test builds only. The serial queue owns the current file and sample clock.
final class FolderAudio: @unchecked Sendable {
    private let folder: URL
    private let log: RunLog
    private let queue = DispatchQueue(label: "SpaceWalk.testAudio")
    private var timer: DispatchSourceTimer?
    private let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
    private var current: AVAudioFile?
    private var sample: Int64 = 0
    private var started: Double = 0
    private var rejected: Set<String> = []

    init(folder: URL, log: RunLog) throws {
        self.folder = folder
        self.log = log
        guard validFolder else { throw CocoaError(.fileReadNoPermission) }
    }

    private var validFolder: Bool {
        var info = stat()
        return lstat(folder.path, &info) == 0 && info.st_uid == getuid()
            && info.st_mode & S_IFMT == S_IFDIR && info.st_mode & 0o7777 == 0o700
    }

    func start(_ send: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void) {
        queue.sync {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.setEventHandler { [weak self] in self?.tick(send) }
            timer.schedule(deadline: .now(), repeating: .milliseconds(50), leeway: .milliseconds(1))
            self.timer = timer
            timer.resume()
        }
    }

    func stop() {
        queue.sync {
            timer?.cancel()
            timer = nil
            current = nil
        }
    }

    private func next() -> AVAudioFile? {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: folder.path),
              let name = entries.filter({ !rejected.contains($0) && $0.wholeMatch(of: /[0-9]{3}\.wav/) != nil }).min()
        else { return nil }
        let url = folder.appendingPathComponent(name)
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              let file = try? AVAudioFile(forReading: url),
              file.fileFormat.commonFormat == .pcmFormatInt16, file.fileFormat.channelCount == 1,
              file.fileFormat.sampleRate == 16_000, file.length > 0 else {
            rejected.insert(name)
            log.log("audio_feed", ["file": .string(name), "error": .string("invalid"), "ms": .number(0)])
            return nil
        }
        started = Mono.now()
        return file
    }

    private func tick(_ send: @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void) {
        guard validFolder, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 800) else { return }
        if current == nil { current = next() }
        if let file = current {
            do { try file.read(into: buffer, frameCount: 800) }
            catch { rejected.insert(file.url.lastPathComponent); current = nil; return }
        } else {
            buffer.frameLength = 800
            buffer.floatChannelData?[0].initialize(repeating: 0, count: 800)
        }
        send(buffer, AVAudioTime(sampleTime: sample, atRate: 16_000))
        sample += Int64(buffer.frameLength)
        guard let file = current, file.framePosition >= file.length else { return }
        current = nil
        let name = file.url.lastPathComponent
        var fields: [String: JSONValue] = ["file": .string(name), "ms": .number(((Mono.now() - started) * 1000).rounded())]
        do { try FileManager.default.moveItem(at: file.url, to: file.url.deletingPathExtension().appendingPathExtension("played")) }
        catch { rejected.insert(name); fields["error"] = .string("rename") }
        log.log("audio_feed", fields)
    }
}
#endif
