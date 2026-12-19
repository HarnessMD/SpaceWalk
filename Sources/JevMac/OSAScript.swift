import Foundation
import Synchronization
import JevCore

/// Runs one AppleScript in `osascript`, never on the main thread, so a stuck app cannot freeze the notch.
/// The process is killed when the limit passes. A timeout does not prove the script did nothing.
enum OSAScript {
    enum Failure: Error { case tooLong, timeout, failed }

    /// The script's output. `check` runs while it waits and may throw to stop it early.
    static func run(_ source: String, limit: Double = 2, trackSend: Bool = false, check: () throws -> Void = {}) async throws -> String {
        let data = Data(source.utf8)
        guard data.count <= 16_384 else { throw Failure.tooLong }
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-"]
        process.standardInput = input
        process.standardOutput = output
        // Only Mail sends write a constant marker immediately before the send event.
        // The private pipe is never logged. A preflight error has no marker.
        let marker = trackSend ? Pipe() : nil
        if let marker { process.standardError = marker } else { process.standardError = FileHandle.nullDevice }
        // Read as it comes: a full pipe would stall the script until the limit.
        let reply = Mutex((data: Data(), ended: false))
        output.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil; reply.withLock { $0.ended = true }; return }
            reply.withLock { $0.data.append(chunk) }
        }
        defer { output.fileHandleForReading.readabilityHandler = nil }
        let deadline = Mono.now() + limit
        try process.run()
        defer { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        try input.fileHandleForWriting.write(contentsOf: data)
        try input.fileHandleForWriting.close()
        do {
            while process.isRunning {
                try check()
                guard Mono.now() < deadline else { throw Failure.timeout }
                try await Task.sleep(for: .milliseconds(15))
            }
            guard process.terminationStatus == 0 else { throw Failure.failed }
        } catch {
            if let marker {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                let bytes = marker.fileHandleForReading.readDataToEndOfFile()
                if bytes.range(of: Data("spacewalk-send-started".utf8)) != nil { throw UncheckedInput() }
            }
            throw error
        }
        // The last bytes can arrive just after the process ends.
        while !reply.withLock({ $0.ended }), Mono.now() < deadline + 0.5 { try await Task.sleep(for: .milliseconds(5)) }
        return String(decoding: reply.withLock { $0.data }, as: UTF8.self)
    }

    /// A Swift string as an AppleScript string literal.
    static func literal(_ text: String) -> String {
        let escaped = text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\n", with: "\\n")
        return "\"\(escaped)\""
    }
}
