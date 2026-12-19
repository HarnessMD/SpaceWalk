import Foundation
import JevCore
import Network
import Synchronization

/// `jev-cua brain-check`: one two-step request through the real typed loop, live brain and WebSocket, against a fake
/// model on 127.0.0.1 and a screen in memory. Nothing is looked at, clicked or sent off this Mac.
enum BrainCheck {
    static let words = "if the list is empty, press add item and type buy milk"
    /// Nothing can show that the press on Send worked, so nothing may come after it.
    static let sending = "if the list is ready, press send and then press done"

    static func run(_ args: Args) async throws {
        let openAI = args.string("provider") == "openai"
        let dry = args.flag("dry"), drop = args.flag("drop"), stop = args.flag("stop"), wrong = args.flag("wrong"), send = args.flag("send")
        let words = send ? sending : words
        let server = FakeModel(openAI: openAI, together: args.flag("together"), drop: drop, slow: stop, wrong: wrong,
                               scripts: send ? [sending: [[.init("click", ["name": "Send"])], [.init("click", ["name": "Send"])], [.init("click", ["name": "Done"])],
                                                          [.init("finish", ["outcome": "done", "say": "Sent."])]]] : [:])
        let port = try await server.start()
        let costs = HostedCostTracker(), desk = Desk(), notices = Mutex<[String]>([])
        let brain = LiveSession.rehearsal(port: port, openAI: openAI, costs: costs)
        let tape = VoiceTape()
        let planner = HardPlanner(store: InMemoryCredentialStore(), costs: costs, context: ContextStore(), preferred: { .geminiDecision2 },
                                  front: { desk.front }, capture: { _ in nil }, brain: brain, tape: tape)
        let loop = TypedLoop(perception: desk, decider: NoDecider(), dryRun: dry, notice: { n in notices.withLock { $0.append(n) } },
                             hardPlanner: planner, run: { pick in dry ? Desk.sent(.unknown) : desk.act(pick.candidate) })

        let open = Mono.now()
        await brain.warm()
        let warmMs = (Mono.now() - open) * 1000
        // Half a second of the room, then the key goes down for one and a half seconds. Only the hold may go out.
        let down = Mono.now() - 1.5
        tape.open(at: down)
        for i in 0..<20 { tape.add(Data(repeating: 7, count: VoiceTape.rate / 10 * 2), loud: true, at: down + Double(i - 4) * 0.1) }
        let start = Mono.now(), timeline = RequestTimeline(origin: start, source: .hold)
        let request = Task { await RequestTimeline.$current.withValue(timeline) { await loop.start(words) } }
        if stop {
            while server.callsSent == 0 { try await Task.sleep(for: .milliseconds(5)) }
            let at = Mono.now()
            await loop.stop()
            print("stopped in \(Int((Mono.now() - at) * 1000)) ms")
        }
        let end = await request.value
        let ms = (Mono.now() - start) * 1000
        print("provider \(openAI ? "openai" : "gemini") · open \(Int(warmMs)) ms · request \(Int(ms)) ms · end \(end)")
        print("steps: " + (desk.did.isEmpty ? "none" : desk.did.joined(separator: ", ")))
        print("notch: " + (notices.withLock { $0 }.last ?? "nothing"))
        for line in server.seen { print("  server: " + line) }
        let spend = await costs.snapshot()
        print("spend counted: $\(String(format: "%.4f", spend.dailySpendUSD))")

        var wrongs: [String] = []
        func check(_ ok: Bool, _ what: String) { if !ok { wrongs.append(what) } }
        check(server.keyOK, "the key was not in its header")
        check(server.heardWords, "the words did not arrive")
        check(server.voiceBytes >= VoiceTape.rate * 2, "the voice did not arrive")
        check(server.voiceBytes <= VoiceTape.rate * 3 * server.connections, "sound from before the key went down was sent")
        check(spend.dailySpendUSD > 0, "nothing was counted")
        if stop {
            check(end == .cancelled, "it was not cancelled")
            try await Task.sleep(for: .milliseconds(600))
            check(desk.did.isEmpty, "a step ran after the stop")
        } else if dry {
            if case .shown(let steps) = end { check(steps.count == 2, "not two steps") } else { check(false, "not shown") }
            check(desk.did.isEmpty, "a dry run acted")
        } else if send {
            check(end == .notChecked, "a send nobody could check did not end as not checked")
            check(desk.did == ["press Send"], "something ran after the send, or it ran twice")
        } else if wrong {
            check(desk.did.isEmpty, "a wrong name pressed something")
            if case .failed = end {} else { check(false, "three misses did not fail it") }
        } else {
            check(end == .done, "it did not end done")
            check(desk.did == ["press Add item", "type buy milk"], "not the two steps, once each and in order")
            if drop { check(server.connections == 2, "it did not connect again") }
        }
        guard wrongs.isEmpty else { throw UsageError("brain-check failed: " + wrongs.joined(separator: "; ")) }
        print("ok")
    }

    struct NoDecider: Decider {
        let name = "none"
        let capabilities = DeciderCapabilities(nativeMultiQuestion: false, acceptsImages: false, hosted: false)
        func decide(_ batch: DecisionBatch) async throws -> StepDecisions { throw DeciderError.unavailable("brain-check") }
    }

    /// A list window: "Add item" opens a field, typing fills it.
    private final class Desk: Perceiving {
        private struct State { var field = false, typed = "", did: [String] = [], looks = 0 }
        private let state = Mutex(State())
        private let app = AppIdentity(name: "Lists", bundleId: "example.lists", pid: 4242)
        var front: LiveFront { LiveFront(app: app, windowTitle: "Shopping", focusedRole: state.withLock { $0.field } ? "AXTextField" : nil) }
        var did: [String] { state.withLock { $0.did } }

        func observe() async -> Observation {
            state.withLock { s in
                s.looks += 1
                func element(_ id: String, _ role: String, _ text: String, _ y: Double, editable: Bool = false) -> Element {
                    Element(id: "\(id)-\(s.looks)", role: role, text: text, where: "top-left", editable: editable, secure: false, frame: Frame(x: 10, y: y, width: 80, height: 20))
                }
                var all = [element("add", "button", "Add item, toolbar", 10), element("done", "button", "Done", 40), element("send", "button", "Send", 55)]
                if s.field { all.append(element("name", "textbox", s.typed.isEmpty ? "Item name" : s.typed, 70, editable: true)) }
                return Observation(snapshotId: "s\(s.looks)", takenAt: Mono.now(), app: app, focusedField: s.field ? FocusedField(role: "textbox", label: "Item name") : nil,
                                   elements: all, truncated: false, tookMs: 1)
            }
        }
        func invalidate() async {}
        func fingerprint(app pinned: AppIdentity?) async -> Int? { state.withLock { ($0.field ? 1 : 0) + $0.typed.count * 2 } }

        func act(_ c: Candidate) -> ExecutionOutcome {
            state.withLock { s in
                switch c.action {
                case .clickElement(let id) where id.hasPrefix("add-"): s.field = true; s.did.append("press Add item")
                case .clickElement(let id) where id.hasPrefix("send-"): s.did.append("press Send")
                case .typeText(let text, _) where s.field: s.typed = text; s.did.append("type " + text)
                default: s.did.append("unexpected " + c.action.kind)
                }
            }
            return Self.sent(.unknown)
        }
        static func sent(_ outcome: VerificationOutcome) -> ExecutionOutcome {
            ExecutionOutcome(result: ActionResult(dispatchId: "", status: .acknowledged, detail: "Done.", tookMs: 1),
                             verification: Verification(dispatchId: "", expected: "", observed: "", outcome: outcome, evidence: .none, nextStep: ""))
        }
    }
}

/// The provider's side of the socket: it waits for the set-up, the words and each result, and plays two steps.
final class FakeModel: Sendable {
    private struct State {
        var step = 0, connections = 0, callsSent = 0, voiceBytes = 0
        var keyOK = false, heardWords = false, seen: [String] = [], contents = 0
        var peers: [NWConnection] = []
        var script: [[Call]] = []
    }
    private let state = Mutex(State())
    private let openAI: Bool, together: Bool, drop: Bool, slow: Bool, wrong: Bool
    /// What to play for the words of each request, in place of the one request of `brain-check`.
    private let scripts: [String: [[Call]]]
    private let queue = DispatchQueue(label: "fake-model")
    private let listener = Mutex<NWListener?>(nil)

    init(openAI: Bool, together: Bool, drop: Bool, slow: Bool, wrong: Bool, scripts: [String: [[Call]]] = [:]) {
        self.scripts = scripts
        self.openAI = openAI; self.together = together; self.drop = drop; self.slow = slow; self.wrong = wrong
    }
    var seen: [String] { state.withLock { $0.seen } }
    var callsSent: Int { state.withLock { $0.callsSent } }
    var voiceBytes: Int { state.withLock { $0.voiceBytes } }
    var keyOK: Bool { state.withLock { $0.keyOK } }
    var heardWords: Bool { state.withLock { $0.heardWords } }
    var connections: Int { state.withLock { $0.connections } }

    func start() async throws -> UInt16 {
        let web = NWProtocolWebSocket.Options()
        web.autoReplyPing = true
        let openAI = openAI
        web.setClientRequestHandler(queue) { [weak self] _, headers in
            let key = headers.first { $0.name.lowercased() == (openAI ? "authorization" : "x-goog-api-key") }?.value
            self?.state.withLock { $0.keyOK = key == (openAI ? "Bearer fake-key" : "fake-key") }
            return NWProtocolWebSocket.Response(status: .accept, subprotocol: nil)
        }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        parameters.defaultProtocolStack.applicationProtocols.insert(web, at: 0)
        let made = try NWListener(using: parameters)
        made.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            state.withLock { $0.connections += 1; $0.contents = 0; $0.peers.append(connection) }
            connection.start(queue: queue)
            read(connection)
        }
        listener.withLock { $0 = made }
        return try await withCheckedThrowingContinuation { done in
            let once = Mutex(false)
            made.stateUpdateHandler = { now in
                let result: Result<UInt16, any Error>? = switch now {
                case .ready: made.port.map { .success($0.rawValue) }
                case .failed(let why), .waiting(let why): .failure(why)
                default: nil
                }
                guard let result, once.withLock({ was in defer { was = true }; return !was }) else { return }
                done.resume(with: result)
            }
            made.start(queue: queue)
        }
    }

    private func read(_ c: NWConnection) {
        c.receiveMessage { [weak self] data, _, _, error in
            guard let self, error == nil, let data, !data.isEmpty else { return }
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { openAI ? openAIMessage(json, c) : geminiMessage(json, c) }
            read(c)
        }
    }
    private func send(_ json: [String: Any], _ c: NWConnection) {
        guard let data = try? JSONSerialization.data(withJSONObject: json) else { return }
        let context = NWConnection.ContentContext(identifier: "m", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
        c.send(content: data, contentContext: context, completion: .idempotent)
    }
    private func note(_ line: String) { state.withLock { $0.seen.append(line) } }

    private func heard(_ text: String) {
        let done = text.contains("already_done") && text.contains("Add item")
        // Earlier requests may stand in front of it.
        let mine = scripts.first { text.contains("\"person_said\":\"\($0.key)\",\"screen\"") }?.value
        state.withLock { s in
            if let mine { s.script = mine; s.step = 0; s.heardWords = true }
            if text.contains(BrainCheck.words) { s.heardWords = true }
            if done { s.step = 1 }
        }
        note("request, \(text.utf8.count) bytes" + (done ? ", told of the step already done" : ""))
    }
    private func results(_ bodies: [String], _ c: NWConnection) -> Bool {
        for b in bodies { note("result " + (b.range(of: #""result":"[^"]*""#, options: .regularExpression).map { String(b[$0]) } ?? "?") + (b.contains("\"changed\"") ? " with the screen" : "")) }
        let cut = state.withLock { s in s.step += 1; return drop && s.connections == 1 }
        if cut { note("connection cut"); c.cancel() }
        return !cut
    }

    struct Call: Sendable {
        let name: String, args: [String: String]
        init(_ name: String, _ args: [String: String]) { self.name = name; self.args = args }
    }
    private var batch: [Call] {
        let (step, mine) = state.withLock { ($0.step, $0.script) }
        if !mine.isEmpty { return mine[min(step, mine.count - 1)] }
        if wrong { return [Call("click", ["name": ["Save", "Export", "Archive", "Print"][min(step, 3)]])] }
        let click = Call("click", ["name": "Add item"]), type = Call("type_text", ["text": "Buy milk"])
        let end = Call("finish", ["outcome": "done", "say": "Added buy milk."])
        let script = together ? [[click, type], [end]] : [[click], [type], [end]]
        return script[min(step, script.count - 1)]
    }

    private func reply(_ c: NWConnection) {
        let calls = batch
        state.withLock { $0.callsSent += 1 }
        let work = { [self] in
            if openAI {
                send(["type": "response.created", "response": ["id": "r"]], c)
                send(["type": "response.done", "response": ["status": "completed", "usage": ["input_tokens": 1200, "output_tokens": 20],
                    "output": calls.enumerated().map { ["type": "function_call", "call_id": "c\($0.offset)-\(UUID().uuidString)", "name": $0.element.name,
                        "arguments": String(decoding: try! JSONSerialization.data(withJSONObject: $0.element.args), as: UTF8.self)] }] as [String: Any]], c)
            } else {
                send(["toolCall": ["functionCalls": calls.enumerated().map { ["id": "c\($0.offset)-\(UUID().uuidString)", "name": $0.element.name, "args": $0.element.args] as [String: Any] }],
                      "usageMetadata": ["promptTokenCount": 1200, "responseTokenCount": 20]], c)
            }
        }
        // With --stop the calls arrive after the stop.
        if slow { queue.asyncAfter(deadline: .now() + 0.3, execute: work) } else { work() }
    }

    private func geminiMessage(_ json: [String: Any], _ c: NWConnection) {
        if let setup = json["setup"] as? [String: Any] {
            let resumed = (setup["sessionResumption"] as? [String: Any])?["handle"] != nil
            note("set-up for \(setup["model"] ?? "?")" + (resumed ? ", resumed" : ""))
            send(["setupComplete": [String: Any]()], c)
            send(["sessionResumptionUpdate": ["resumable": true, "newHandle": "h1"]], c)
        } else if let content = json["clientContent"] as? [String: Any] {
            let parts = (content["turns"] as? [[String: Any]])?.first?["parts"] as? [[String: Any]]
            heard(parts?.first?["text"] as? String ?? "")
            if content["turnComplete"] as? Bool == true { reply(c) }
        } else if let input = json["realtimeInput"] as? [String: Any] {
            if let audio = input["audio"] as? [String: Any], let data = (audio["data"] as? String).flatMap({ Data(base64Encoded: $0) }) {
                state.withLock { $0.voiceBytes += data.count }
            }
            if input["activityEnd"] != nil { note("voice, \(voiceBytes) bytes"); reply(c) }
        } else if let answer = json["toolResponse"] as? [String: Any], let all = answer["functionResponses"] as? [[String: Any]] {
            let silent = all.contains { $0["scheduling"] as? String == "SILENT" }
            let bodies = all.map { String(decoding: (try? JSONSerialization.data(withJSONObject: $0["response"] ?? [:])) ?? Data(), as: UTF8.self) }
            guard results(bodies, c) else { return }
            if silent { send(["serverContent": ["turnComplete": true]], c) } else { reply(c) }
        }
    }

    private func openAIMessage(_ json: [String: Any], _ c: NWConnection) {
        switch json["type"] as? String {
        case "session.update":
            note("set-up for \((json["session"] as? [String: Any])?["model"] ?? "?")")
            send(["type": "session.updated", "session": [String: Any]()], c)
        case "conversation.item.create":
            let item = json["item"] as? [String: Any] ?? [:]
            if item["type"] as? String == "function_call_output" { _ = results([item["output"] as? String ?? ""], c); return }
            for part in item["content"] as? [[String: Any]] ?? [] {
                if let text = part["text"] as? String { heard(text) }
                if let data = (part["audio"] as? String).flatMap({ Data(base64Encoded: $0) }) {
                    state.withLock { $0.voiceBytes += data.count }
                    note("voice, \(data.count) bytes")
                }
            }
        case "response.create": reply(c)
        default: break
        }
    }
}
