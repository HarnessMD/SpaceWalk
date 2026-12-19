import Foundation

/// One WebSocket, as the session needs it.
protocol LiveSocket: Sendable {
    func send(_ text: String) async throws
    func receive() async throws -> Data
    func close()
    /// Why the server closed it, once it has.
    var closedFor: BrainFailure? { get }
}

final class URLLiveSocket: LiveSocket {
    private let session: URLSession
    private let task: URLSessionWebSocketTask

    init(_ request: URLRequest) {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpShouldSetCookies = false
        session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        task = session.webSocketTask(with: request)
        task.maximumMessageSize = 16 << 20
        task.resume()
    }
    func send(_ text: String) async throws { try await task.send(.string(text)) }
    func receive() async throws -> Data {
        switch try await task.receive() {
        case .data(let d): d
        case .string(let s): Data(s.utf8)
        @unknown default: Data()
        }
    }
    func close() {
        task.cancel(with: .normalClosure, reason: nil)
        session.finishTasksAndInvalidate()
    }
    var closedFor: BrainFailure? {
        switch (task.response as? HTTPURLResponse)?.statusCode {
        case 401?, 403?: return .invalidKey
        case 402?: return .billing
        case 429?: return .rateLimited
        default: break
        }
        // Gemini takes any key at first and then closes with a sentence. Only its meaning is kept.
        let why = task.closeReason.map { String(decoding: $0, as: UTF8.self).lowercased() } ?? ""
        if why.contains("api key") || why.contains("credential") { return .invalidKey }
        if why.contains("quota") || why.contains("billing") { return .billing }
        return task.closeCode == .invalid ? nil : .refused
    }
}

/// The live brain over one provider's socket.
///
/// The socket opens when the talk key goes down or, hands-free, when this Mac first makes out words, whoever they are
/// for, so it is ready by the time a sentence is accepted. It stays open between requests and closes after `idle` seconds: Gemini ends a session itself
/// after 120 s without a message and asks clients not to hold idle ones. The next one takes the context up again by
/// its handle, or is told the last requests in words.
public actor LiveSession: LiveBrain {
    typealias Dial = @Sendable (URLRequest) -> any LiveSocket

    struct Timing: Sendable {
        /// To open and set up. Longer, and today's path is the faster one.
        var open = 4.0
        /// With nothing heard from the model while it owes an answer.
        var answer = 8.0
        var idle = 110.0
        /// The model's last words after its request is over.
        var drain = 1.5
    }

    private enum State { case closed, opening, idle, running, draining }

    private let store: any CredentialStoring
    private let costs: HostedCostTracker
    private let log: RunLog?
    private let wires: @Sendable () throws -> [any LiveWire]
    private let dial: Dial
    private let timing: Timing
    private let enabled: @Sendable () -> Bool

    private var state = State.closed
    private var wire: (any LiveWire)?
    private var socket: (any LiveSocket)?
    /// Anything a connection before this one still delivers is dropped.
    private var connection = 0
    private var opening: Task<Void, any Error>?
    private var ready: CheckedContinuation<Void, any Error>?
    private var reader: Task<Void, Never>?
    private var out: AsyncStream<BrainEvent>.Continuation?
    private var watchdog: Task<Void, Never>?
    private var idler: Task<Void, Never>?
    private var handle: (model: String, value: String)?
    private var closing = false
    /// Calls the model waits on. Google's docs do not rule out a `turnComplete` before their answer: it ends nothing.
    private var owed = false
    /// Counts `cancel`: a request that was waiting for the socket sends nothing after one.
    private var stops = 0
    private var failure = BrainFailure.network
    private var notBefore = 0.0, delay = 0.3
    /// This connection was opened for speech that may not be for SpaceWalk, and no request has used it yet.
    private var guessed = false
    /// Such connections in a row that nothing came of, and when speech may open one again.
    private var wasted = 0, hearAfter = 0.0
    /// The last cold opening, and what the last request waited for its connection. Zero when it was ready.
    public private(set) var openMs = 0.0, waitedMs = 0.0
    private var reserved: (day: String, usd: Double)?
    private var context = 2500
    private var asked: Double?
    /// The last requests and how they ended, in words of the person's and ours. In memory only.
    private var past: [JSONValue] = []
    /// The connection knows nothing of `past` yet.
    private var fresh = true

    public init(store: any CredentialStoring, costs: HostedCostTracker, log: RunLog? = nil) {
        self.init(store: store, costs: costs, log: log, timing: Timing(), enabled: { LiveBrainSettings.isOn },
                  wires: { try Self.wires() }, dial: { URLLiveSocket($0) })
    }

    init(store: any CredentialStoring, costs: HostedCostTracker, log: RunLog?, timing: Timing, enabled: @escaping @Sendable () -> Bool,
         wires: @escaping @Sendable () throws -> [any LiveWire], dial: @escaping Dial) {
        self.store = store; self.costs = costs; self.log = log; self.timing = timing; self.enabled = enabled; self.wires = wires; self.dial = dial
    }

    /// Gemini first, unless the person picked OpenAI.
    static func wires() throws -> [any LiveWire] {
        let table = try HardModels.load()
        guard table.valid else { throw BrainFailure.protocolError }
        let hidden = UserDefaults.standard.string(forKey: LiveBrainSettings.gemini).flatMap { GeminiWire.models.contains($0) ? $0 : nil }
        let gemini = GeminiWire(model: hidden ?? table.gemini.live ?? HardModels.liveGemini, system: BrainPrompt.system, tools: BrainTools.all)
        let openAI = OpenAIWire(model: table.openAI.live ?? HardModels.liveOpenAI, system: BrainPrompt.system, tools: BrainTools.all)
        return UserDefaults.standard.string(forKey: HardModels.provider) == DeciderBackendID.gpt6Luna.rawValue ? [openAI, gemini] : [gemini, openAI]
    }

    public nonisolated var isOn: Bool { enabled() }

    // MARK: Opening

    public func warm() async {
        guard enabled(), state == .closed || state == .opening else { return }
        guessed = false
        try? await open()
    }

    public func hasKey() async -> Bool {
        (try? await choose()) != nil
    }

    public func ready() async -> Bool {
        guard enabled() else { return false }
        guessed = false
        try? await open()
        return state == .idle || state == .draining
    }

    /// A television or a meeting must not hold a connection open all day. After one that was not used, speech opens the
    /// next after a minute, then two, four, and so on to half an hour. A request or the talk key is never held back.
    public func hear() async {
        guard enabled(), state == .closed, opening == nil, Mono.now() >= max(hearAfter, notBefore) else { return }
        guessed = true
        try? await open()
    }

    private func open() async throws {
        switch state {
        case .idle, .running, .draining: return
        case .closed, .opening: break
        }
        if let opening { return try await opening.value }
        guard Mono.now() >= notBefore else { throw BrainFailure.network }
        state = .opening
        let task = Task { try await self.connect() }
        opening = task
        defer { opening = nil }
        try await task.value
    }

    private func connect() async throws {
        let start = Mono.now()
        do {
            guard var wire = try await choose() else { throw BrainFailure.missingKey }
            guard let key = try? await store.load(for: wire.backend), !key.isEmpty else { throw BrainFailure.missingKey }
            let resume = wire.resumes && handle?.model == wire.model ? handle?.value : nil
            do { try await handshake(&wire, key, resume) } catch where resume != nil {
                // A handle that is too old fails the whole set-up.
                handle = nil
                try await handshake(&wire, key, nil)
            }
            fresh = resume == nil || handle == nil
            delay = 0.3; notBefore = 0; closing = false
            state = .idle
            rest()
            openMs = ((Mono.now() - start) * 1000).rounded()
            log?.log("brain_open", ["model": .string(wire.model), "resumed": .bool(!fresh), "guessed": .bool(guessed), "ms": .number(openMs)])
        } catch {
            let why = error as? BrainFailure ?? .network
            failure = why
            if let wire { failedBackend = wire.backend }
            hangUp()
            if why != .missingKey {
                notBefore = Mono.now() + 0.3
                hearAfter = max(hearAfter, Mono.now() + delay)
                delay = min(30, delay * 2)
            }
            log?.log("brain_open", ["failed": .string(why.rawValue), "ms": .number(((Mono.now() - start) * 1000).rounded())])
            throw why
        }
    }

    private var failedBackend: DeciderBackendID?

    private func choose() async throws -> (any LiveWire)? {
        let choices = try wires()
        for wire in choices where wire.backend != failedBackend {
            if await store.hasKey(for: wire.backend) { return wire }
        }
        for wire in choices where wire.backend == failedBackend {
            if await store.hasKey(for: wire.backend) { return wire }
        }
        return nil
    }

    private func handshake(_ wire: inout any LiveWire, _ key: String, _ handle: String?) async throws {
        drop()
        let socket = dial(wire.request(key: key))
        let messages = wire.setup(handle: handle)
        self.wire = wire; self.socket = socket
        connection += 1
        let mine = connection, limit = timing.open
        let timer = Task { [weak self] in
            try await Task.sleep(for: .seconds(limit))
            await self?.lost(mine, .timeout)
        }
        defer { timer.cancel() }
        do { for m in messages { try await socket.send(m) } } catch { throw socket.closedFor ?? .network }
        guard mine == connection, self.socket != nil else { throw BrainFailure.timeout }
        reader = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let data = try await socket.receive()
                    guard let self else { return }
                    await self.got(data, mine)
                } catch {
                    await self?.lost(mine, socket.closedFor ?? .network)
                    return
                }
            }
        }
        try await withCheckedThrowingContinuation { ready = $0 }
        if let now = self.wire { wire = now }
    }

    // MARK: A request

    public func begin(_ turn: BrainTurn) async throws -> AsyncStream<BrainEvent> {
        guard enabled() else { throw BrainFailure.off }
        out?.finish(); out = nil
        let asked = Mono.now(), cold = state != .idle
        if state == .draining {
            // The end of the last answer is nearly out. Anything it still says must not end this request.
            let limit = Mono.now() + timing.drain
            while state == .draining, Mono.now() < limit { try await Task.sleep(for: .milliseconds(20)) }
        }
        if state == .draining || state == .running || closing { hangUp() }
        let mine = stops
        guessed = false; wasted = 0; hearAfter = 0
        if state != .idle {
            let task = Task { try await self.open() }
            // Not awaited: a stop must not wait for a slow network.
            while state != .idle, mine == stops, !Task.isCancelled {
                if state == .closed, opening == nil, Mono.now() < notBefore { break }
                try await Task.sleep(for: .milliseconds(10))
                if state == .closed, opening == nil { _ = try await task.value }
            }
        }
        guard mine == stops, !Task.isCancelled else { throw CancellationError() }
        guard state == .idle, wire != nil else { throw failure }
        waitedMs = cold ? ((Mono.now() - asked) * 1000).rounded() : 0
        log?.log("brain_begin", ["waited_ms": .number(waitedMs)])
        var turn = turn
        if fresh, !past.isEmpty { turn.text = WireJSON.text(["earlier_requests": past.map(WireJSON.plain)]) + "\n" + turn.text }
        let (stream, continuation) = AsyncStream<BrainEvent>.makeStream()
        out = continuation
        state = .running; owed = false
        idler?.cancel()
        try await reserve(bytes: turn.text.utf8.count, voice: turn.voice?.count ?? 0, picture: turn.picture != nil)
        guard mine == stops else { throw CancellationError() }
        guard state == .running else { throw BrainFailure.network }
        fresh = false
        try await send(wire?.begin(turn) ?? [])
        return stream
    }

    public func answer(_ results: [BrainResult]) async throws {
        guard state == .running, wire != nil else { throw BrainFailure.network }
        let bytes = results.reduce(0) { $0 + WireJSON.text(WireJSON.plain($1.body)).utf8.count }
        try await reserve(bytes: bytes, voice: 0, picture: results.contains { $0.picture != nil })
        guard state == .running else { throw BrainFailure.network }
        owed = false
        try await send(wire?.answer(results) ?? [])
    }

    public func finish(words: String, outcome: String, last: [BrainResult]) async {
        past.append(["person_said": .string(String(words.prefix(300))), "ended": .string(String(outcome.prefix(120)))])
        if past.count > 6 { past.removeFirst() }
        out?.finish(); out = nil
        watchdog?.cancel()
        guard state == .running else { return }
        if last.isEmpty { state = .idle } else {
            state = wire?.trails == true ? .draining : .idle
            do { for m in wire?.close(last) ?? [] { try await socket?.send(m) } } catch { hangUp() }
            let mine = connection, limit = timing.drain
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(limit))
                await self?.drained(mine)
            }
        }
        if closing { hangUp() } else { rest() }
    }

    private func drained(_ mine: Int) { if mine == connection, state == .draining { state = .idle } }

    /// A provider has no "stop" that also takes back calls on their way, so the connection goes. Opening another is cheap.
    public func cancel() async {
        stops += 1
        out?.finish(); out = nil
        guard state == .running else { return }
        handle = nil
        hangUp()
    }

    // MARK: Messages

    private func send(_ messages: [String]) async throws {
        guard let socket else { throw BrainFailure.network }
        asked = Mono.now()
        watch()
        do { for m in messages { try await socket.send(m) } } catch { throw socket.closedFor ?? .network }
    }

    private func got(_ data: Data, _ mine: Int) async {
        guard mine == connection, var wire else { return }
        let events = wire.read(data)
        self.wire = wire
        for event in events {
            guard mine == connection else { return }
            switch event {
            case .ready: ready?.resume(); ready = nil
            case .handle(let value): handle = (wire.model, value)
            case .closing: closing = true; if state == .idle { hangUp() }
            case .usage(let usage): await settle(usage, wire.prices)
            case .send(let message): try? await socket?.send(message)
            case .failed(let why): lost(mine, why)
            case .text(let words): if state == .running { heard(); watch(); out?.yield(.text(words)) }
            case .calls(let calls):
                // The steps run on this Mac now, at their own pace.
                if state == .running { heard(); watchdog?.cancel(); owed = true; out?.yield(.calls(calls)) }
            case .cancelled(let ids): if state == .running { out?.yield(.cancelled(ids)) }
            case .done:
                if state == .draining { state = .idle; continue }
                guard state == .running, !owed else { continue }
                heard(); watchdog?.cancel()
                out?.yield(.done)
            }
        }
    }

    /// The model's time to its first word or call after it was asked.
    private func heard() {
        guard let asked else { return }
        self.asked = nil
        log?.log("brain_turn", ["first_ms": .number(((Mono.now() - asked) * 1000).rounded()), "context_tokens": .number(Double(context))])
    }

    private func watch() {
        watchdog?.cancel()
        let mine = connection, limit = timing.answer
        watchdog = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(limit)) } catch { return }
            await self?.lost(mine, .timeout)
        }
    }

    private func rest() {
        idler?.cancel()
        let mine = connection, limit = timing.idle
        idler = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(limit)) } catch { return }
            await self?.sleep(mine)
        }
    }

    private func sleep(_ mine: Int) { if mine == connection, state == .idle || state == .draining { hangUp() } }

    private func lost(_ mine: Int, _ why: BrainFailure) {
        guard mine == connection else { return }
        let stream = out
        out = nil
        // Calls were open: that point cannot be taken up again.
        if state == .running { handle = nil; failedBackend = wire?.backend }
        hangUp(why)
        stream?.yield(.lost(why)); stream?.finish()
    }

    private func hangUp(_ why: BrainFailure = .network) {
        drop()
        if guessed {
            guessed = false
            wasted += 1
            hearAfter = Mono.now() + min(1800, 60 * pow(2, Double(min(wasted, 6) - 1)))
        }
        connection += 1
        state = .closed; closing = false
        watchdog?.cancel(); idler?.cancel()
        ready?.resume(throwing: why); ready = nil
    }

    private func drop() {
        reader?.cancel(); reader = nil
        socket?.close(); socket = nil
        wire = nil
    }

    // MARK: The daily limit

    /// Every turn is billed for the whole context, so the estimate is what it held last time and what is added now.
    private func reserve(bytes: Int, voice: Int, picture: Bool) async throws {
        guard let prices = wire?.prices else { throw BrainFailure.network }
        var guess = BrainUsage()
        guess.textIn = context + bytes / 3
        guess.audioIn = voice / 2 / VoiceTape.rate * 32
        guess.imageIn = picture ? 1500 : 0
        guess.audioOut = 150; guess.textOut = 150
        let usd = prices.cost(guess)
        reserved = nil
        guard let day = await costs.reserveLive(usd: usd, picture: Double(guess.imageIn) * prices.imageIn / 1_000_000) else {
            hangUp(.budget)
            throw BrainFailure.budget
        }
        reserved = (day, usd)
    }

    private func settle(_ usage: BrainUsage, _ prices: BrainPrices) async {
        if usage.input > 0 { context = usage.input }
        let before = reserved
        reserved = nil
        await costs.settleLive(day: before?.day, reserved: before?.usd ?? 0, actual: prices.cost(usage))
    }
}

extension LiveSession {
    /// Closes the connection and forgets its context and the requests before.
    public func reset() {
        failedBackend = nil
        guard state != .opening else { return }
        hangUp()
        handle = nil; past = []; context = 2500
    }

    public static var trialModels: [String] { GeminiWire.models + [HardModels.liveOpenAI] }
    public static func backend(of model: String) -> DeciderBackendID { GeminiWire.models.contains(model) ? .geminiDecision2 : .gpt6Luna }

    /// One named model on the person's key, whatever the settings say. For `brain-trial`, which asks for it by name and
    /// shows it made-up screens only.
    public static func trial(model: String, store: any CredentialStoring, costs: HostedCostTracker) -> LiveSession {
        LiveSession(store: store, costs: costs, log: nil, timing: Timing(), enabled: { true }, wires: {
            backend(of: model) == .geminiDecision2 ? [GeminiWire(model: model, system: BrainPrompt.system, tools: BrainTools.all)]
                : [OpenAIWire(model: model, system: BrainPrompt.system, tools: BrainTools.all)]
        }, dial: { URLLiveSocket($0) })
    }

    /// The same session against a fake model on this Mac, for `brain-check`. Only a loopback port can be given, so
    /// nothing in here can reach a provider.
    public static func rehearsal(port: UInt16, openAI: Bool, costs: HostedCostTracker, model: String? = nil, idle: Double = 110, log: RunLog? = nil) -> LiveSession {
        var timing = Timing()
        timing.open = 2; timing.answer = 3; timing.idle = idle
        let url = URL(string: "ws://127.0.0.1:\(port)/")!
        let store = InMemoryCredentialStore(initial: [openAI ? .gpt6Luna : .geminiDecision2: "fake-key"])
        return LiveSession(store: store, costs: costs, log: log, timing: timing, enabled: { true }, wires: {
            if openAI {
                var wire = OpenAIWire(model: HardModels.liveOpenAI, system: BrainPrompt.system, tools: BrainTools.all)
                wire.url = url
                return [wire]
            }
            var wire = GeminiWire(model: model ?? HardModels.liveGemini, system: BrainPrompt.system, tools: BrainTools.all)
            wire.url = url
            return [wire]
        }, dial: { URLLiveSocket($0) })
    }
}
