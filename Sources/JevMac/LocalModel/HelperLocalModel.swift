import Darwin
import Foundation
import JevCore

/// The local model as a helper process: `planner_helper.py` runs the weights with MLX, and this class talks to it
/// in JSON lines over a Unix socket only this user can open. The helper serves this process alone and exits when
/// the socket closes, so quitting the app, or a crash, never leaves it running.
///
/// A process of its own, because MLX in Swift cannot be built without Xcode's Metal compiler, and because the
/// model's memory is then one number that can be read, capped and given back by ending the process.
public final class HelperLocalModel: LocalModel, @unchecked Sendable {
    public let config: LocalModelConfig
    private let log: LocalModelLog?

    private let lock = NSLock()
    // Everything below is read and written under `lock`.
    private var process: Process?
    private var fd: Int32 = -1
    private var nextId = 1
    private var pending: [Int: Pending] = [:]
    private var running: Int?
    private var loading: Task<LocalModelLoad, Error>?
    private var ready: HelperEvent?
    private var readyWaiter: CheckedContinuation<HelperEvent, Error>?
    private var failure: LocalModelError?

    private struct Pending {
        let continuation: CheckedContinuation<Arrival, Error>
        let sentAt: Double
        var firstTokenAt: Double?
    }
    private struct Arrival: Sendable {
        let event: HelperEvent
        let sentAt: Double, firstTokenAt: Double?, doneAt: Double
        var timeline: LocalModelTimeline {
            LocalModelTimeline(
                firstTokenMs: firstTokenAt.map { ($0 - sentAt) * 1000 }, totalMs: (doneAt - sentAt) * 1000, model: event.ms ?? [:],
                promptTokens: event.promptTokens ?? event.prefixTokens ?? 0, cachedTokens: event.cachedTokens ?? 0, outTokens: event.outTokens ?? 0)
        }
    }

    public init(config: LocalModelConfig = .resolve(), log: LocalModelLog? = nil) {
        self.config = config
        self.log = log
    }

    deinit { stop() }

    // MARK: LocalModel

    public func load() async throws -> LocalModelLoad {
        let (task, fresh): (Task<LocalModelLoad, Error>, Bool) = lock.withLock {
            if let loading { return (loading, false) }
            let task = Task { try await self.start() }
            loading = task
            return (task, true)
        }
        do {
            let load = try await task.value
            return fresh ? load : LocalModelLoad(coldMs: 0, stages: load.stages, pid: load.pid)
        } catch {
            lock.withLock { if fresh { loading = nil } }
            throw error
        }
    }

    @discardableResult
    public func prewarm(prefix: String?) async throws -> LocalModelTimeline {
        _ = try await load()
        let timeline = try await call { HelperRequest(op: "prewarm", id: $0, prefix: prefix) }.timeline
        log?("local_model_prewarm", timeline.fields)
        return timeline
    }

    public func generate(prompt: String, allowedIds: [String], options: LocalModelOptions) async throws -> LocalModelReply {
        _ = try await load()
        let arrival = try await call(generating: true) {
            HelperRequest(op: "generate", id: $0, prompt: prompt, allowed: allowedIds, slots: options.slots, allowNone: options.allowNone,
                          maxTokens: options.maxTokens, maxSteps: options.maxSteps, maxValueTokens: options.maxValueTokens, raw: options.raw)
        }
        let event = arrival.event
        if event.end == "cancelled" { throw CancellationError() }
        // The helper only writes ids from the list; this is the same promise kept on this side of the socket.
        let legal = Set(allowedIds)
        let steps = (event.steps ?? []).filter { legal.contains($0.id) || ($0.id == "none" && options.allowNone) }
        let reply = LocalModelReply(
            steps: steps, json: Self.json(steps), text: event.text ?? "", confidence: event.confidence ?? 0,
            repaired: (event.repaired ?? false) || steps.count != (event.steps ?? []).count, end: event.end ?? "", timeline: arrival.timeline)
        var fields = reply.timeline.fields
        fields["steps"] = .number(Double(steps.count)); fields["end"] = .string(reply.end)
        fields["confidence"] = .number(reply.confidence); fields["repaired"] = .bool(reply.repaired)
        log?("local_model_generate", fields)
        return reply
    }

    public func cancel() {
        if let id = lock.withLock({ running }) { cancel(id: id) }
    }

    public func memory() async throws -> LocalModelMemory {
        let load = try await load()
        let event = try await call { HelperRequest(op: "stats", id: $0) }.event
        return LocalModelMemory(
            footprintMB: Self.footprintMB(pid: load.pid), residentPeakMB: event.rssPeakMb ?? 0, gpuActiveMB: event.mlxActiveMb ?? 0,
            gpuPeakMB: event.mlxPeakMb ?? 0, gpuCacheMB: event.mlxCacheMb ?? 0)
    }

    public func shutdown() { stop() }

    // MARK: The helper process

    private func start() async throws -> LocalModelLoad {
        if let missing = config.firstMissing() { throw missing }
        let began = Mono.now()
        let socket = config.socketDirectory.appendingPathComponent("spacewalk-planner-\(getpid())-\(UUID().uuidString.prefix(8)).sock").path
        guard socket.utf8.count < 104 else { throw LocalModelError.socketPathTooLong(socket) }

        let process = Process()
        process.executableURL = config.python
        process.arguments = [config.helperScript.path, "--socket", socket, "--model", config.modelDirectory.path, "--cache-mb", String(config.cacheMB)]
            + (config.adapterDirectory.map { ["--adapter", $0.path] } ?? [])
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        // Nothing the helper needs comes from the network: keep its libraries from trying.
        process.environment = ProcessInfo.processInfo.environment.merging(
            ["HF_HUB_OFFLINE": "1", "TRANSFORMERS_OFFLINE": "1", "TOKENIZERS_PARALLELISM": "false", "PYTHONUNBUFFERED": "1"]) { _, new in new }
        do { try process.run() } catch { throw LocalModelError.runtimeFailed("\(config.python.path) did not start: \(error.localizedDescription)") }

        // The helper binds the socket before it loads anything, so this connects within a few ms of Python starting.
        var fd: Int32 = -1
        while fd < 0 {
            fd = Self.connect(to: socket)
            if fd >= 0 { break }
            guard process.isRunning else { throw LocalModelError.runtimeFailed("the helper ended with status \(process.terminationStatus) before it could be reached") }
            guard Mono.now() - began < 30 else { process.terminate(); throw LocalModelError.runtimeFailed("the helper did not open its socket within 30 s") }
            do { try await Task.sleep(for: .milliseconds(5)) } catch { process.terminate(); throw error }
        }
        let connected = fd
        lock.withLock { self.process = process; self.fd = connected; self.ready = nil; self.failure = nil }
        let reader = Thread { [weak self] in
            Self.read(connected) { self?.handle($0, at: $1) } end: { if let self { self.closed(connected) } else { close(connected) } }
        }
        reader.name = "spacewalk.local-model.reader"
        reader.start()

        let event: HelperEvent = try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if let ready { lock.unlock(); continuation.resume(returning: ready) }
            else if let failure { lock.unlock(); continuation.resume(throwing: failure) }
            else { readyWaiter = continuation; lock.unlock() }
        }
        let load = LocalModelLoad(coldMs: (Mono.now() - began) * 1000, stages: event.stages, pid: event.pid ?? process.processIdentifier)
        var fields: [String: JSONValue] = ["cold_ms": .number(load.coldMs.rounded())]
        for (name, ms) in load.stages { fields[name] = .number(ms.rounded()) }
        log?("local_model_load", fields)
        return load
    }

    private func stop() {
        let (fd, process): (Int32, Process?) = lock.withLock {
            defer { self.fd = -1; self.process = nil; loading = nil; ready = nil }
            return (self.fd, self.process)
        }
        if fd >= 0 { Darwin.shutdown(fd, SHUT_RDWR) }  // the reader sees the end, fails what is waiting and closes it
        if let process, process.isRunning { process.terminate() }
    }

    // MARK: Requests

    private func call(generating: Bool = false, _ make: (Int) -> HelperRequest) async throws -> Arrival {
        let id = lock.withLock { defer { nextId += 1 }; return nextId }
        let request = make(id)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Arrival, Error>) in
                lock.lock()
                let fd = self.fd
                guard fd >= 0 else { lock.unlock(); continuation.resume(throwing: LocalModelError.runtimeGone); return }
                pending[id] = Pending(continuation: continuation, sentAt: Mono.now())
                if generating { running = id }
                // Written under the lock, so two calls' lines never mix and each is sent after it is registered.
                let sent = Self.write(request, to: fd)
                let failed = sent ? nil : pending.removeValue(forKey: id)
                lock.unlock()
                failed?.continuation.resume(throwing: LocalModelError.runtimeGone)
            }
        } onCancel: {
            self.cancel(id: id)
        }
    }

    private func cancel(id: Int) {
        lock.withLock { if fd >= 0 { _ = Self.write(HelperRequest(op: "cancel", id: id), to: fd) } }
    }

    private func handle(_ line: Data, at: Double) {
        guard let event = try? JSONDecoder().decode(HelperEvent.self, from: line) else { return }
        lock.lock()
        switch (event.event, event.id) {
        case ("ready", _):
            ready = event
            let waiter = readyWaiter; readyWaiter = nil
            lock.unlock()
            waiter?.resume(returning: event)
        case ("first_token", let id?):
            if pending[id]?.firstTokenAt == nil { pending[id]?.firstTokenAt = at }
            lock.unlock()
        case ("done", let id?):
            let waiting = pending.removeValue(forKey: id)
            if running == id { running = nil }
            lock.unlock()
            if let waiting { waiting.continuation.resume(returning: Arrival(event: event, sentAt: waiting.sentAt, firstTokenAt: waiting.firstTokenAt, doneAt: at)) }
        case ("error", let id):
            let error = LocalModelError.runtimeFailed(event.message ?? "unknown")
            let waiting = id.flatMap { pending.removeValue(forKey: $0) }
            if running == id { running = nil }
            var waiter: CheckedContinuation<HelperEvent, Error>?
            if id == nil { failure = error; waiter = readyWaiter; readyWaiter = nil }
            lock.unlock()
            waiting?.continuation.resume(throwing: error)
            waiter?.resume(throwing: error)
        default:
            lock.unlock()
        }
    }

    /// The socket ended: the helper quit, crashed or was stopped. Every call that is waiting fails, and the next `load()` starts a new helper.
    private func closed(_ fd: Int32) {
        lock.lock()
        let waiting = pending.values.map(\.continuation); pending = [:]; running = nil
        let waiter = readyWaiter; readyWaiter = nil
        if self.fd == fd { self.fd = -1; process = nil; loading = nil; ready = nil; failure = failure ?? .runtimeGone }
        let error = failure ?? .runtimeGone
        lock.unlock()
        close(fd)
        for continuation in waiting { continuation.resume(throwing: error) }
        waiter?.resume(throwing: error)
    }

    // MARK: Socket

    private static func connect(to path: String) -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            for (i, byte) in bytes.enumerated() where i < buffer.count - 1 { buffer[i] = byte }
        }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        if result != 0 { close(fd); return -1 }
        return fd
    }

    private static func write(_ request: HelperRequest, to fd: Int32) -> Bool {
        guard var data = try? JSONEncoder().encode(request) else { return false }
        data.append(0x0A)
        return data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let n = Darwin.write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return false }
                offset += n
            }
            return true
        }
    }

    /// Reads lines until the socket ends. Each line is stamped as it arrives, before it is parsed.
    private static func read(_ fd: Int32, line: (Data, Double) -> Void, end: () -> Void) {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { break }
            let at = Mono.now()
            buffer.append(contentsOf: chunk[0..<n])
            while let newline = buffer.firstIndex(of: 0x0A) {
                line(buffer.subdata(in: buffer.startIndex..<newline), at)
                buffer.removeSubrange(buffer.startIndex...newline)
            }
        }
        end()
    }

    // MARK: Small things

    static func json(_ steps: [LocalModelStep]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = (try? encoder.encode(["steps": steps])) ?? Data("{\"steps\":[]}".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    /// The process's memory as Activity Monitor counts it.
    static func footprintMB(pid: Int32) -> Double? {
        var info = rusage_info_v2()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) }
        }
        return result == 0 ? Double(info.ri_phys_footprint) / 1_000_000 : nil
    }
}

/// One line to the helper. Keys are spelled out: a key strategy would also rewrite workflow ids and slot names.
struct HelperRequest: Encodable {
    var op: String
    var id: Int
    var prompt: String?
    var allowed: [String]?
    var slots: [String: [String]]?
    var allowNone: Bool?
    var maxTokens: Int?
    var maxSteps: Int?
    var maxValueTokens: Int?
    var raw: Bool?
    var prefix: String?

    enum CodingKeys: String, CodingKey {
        case op, id, prompt, allowed, slots, raw, prefix
        case allowNone = "allow_none", maxTokens = "max_tokens", maxSteps = "max_steps", maxValueTokens = "max_value_tokens"
    }
}

/// One line from the helper.
struct HelperEvent: Decodable, Sendable {
    var event: String
    var id: Int?
    var message: String?
    var steps: [LocalModelStep]?
    var text: String?
    var end: String?
    var confidence: Double?
    var repaired: Bool?
    var ms: [String: Double]?
    var promptTokens: Int?, cachedTokens: Int?, outTokens: Int?, prefixTokens: Int?
    var pid: Int32?
    var startMs: Double?, importMs: Double?, weightsMs: Double?, tokenizerMs: Double?, warmMs: Double?
    var rssPeakMb: Double?, mlxActiveMb: Double?, mlxPeakMb: Double?, mlxCacheMb: Double?

    enum CodingKeys: String, CodingKey {
        case event, id, message, steps, text, end, confidence, repaired, ms, pid
        case promptTokens = "prompt_tokens", cachedTokens = "cached_tokens", outTokens = "out_tokens", prefixTokens = "prefix_tokens"
        case startMs = "start_ms", importMs = "import_ms", weightsMs = "weights_ms", tokenizerMs = "tokenizer_ms", warmMs = "warm_ms"
        case rssPeakMb = "rss_peak_mb", mlxActiveMb = "mlx_active_mb", mlxPeakMb = "mlx_peak_mb", mlxCacheMb = "mlx_cache_mb"
    }

    var stages: [String: Double] {
        var out: [String: Double] = [:]
        if let startMs { out["start_ms"] = startMs }
        if let importMs { out["import_ms"] = importMs }
        if let weightsMs { out["weights_ms"] = weightsMs }
        if let tokenizerMs { out["tokenizer_ms"] = tokenizerMs }
        if let warmMs { out["warm_ms"] = warmMs }
        return out
    }
}
