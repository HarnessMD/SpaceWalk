import Foundation
import Testing
@testable import JevMac

@MainActor private final class Decisions: ConfirmationCommands {
    var results: [CardDecision] = []
    var stopped = false
    func resolve(id: UUID, decision: CardDecision) { results.append(decision) }
    func stopAll() { stopped = true }
}

@MainActor struct ConfirmationCardTests {
    let start = ContinuousClock.now
    private let commands = Decisions()

    private func makeRequest() -> ConfirmationRequest {
        ConfirmationRequest(id: UUID(), question: "Send?", preview: "Hi",
                            origin: .user(words: "Say Hi", span: 4..<6), issued: start, commands: commands, category: "Send", reason: "Cannot undo")
    }

    @Test func countdownAndLateClick() {
        let request = makeRequest()
        #expect(request.remaining(at: start) == 30)
        #expect(request.remaining(at: start + .milliseconds(29999)) == 1)
        #expect(request.remaining(at: start + .seconds(30)) == 0)
        request.finish(yes: true, at: start + .seconds(30))
        #expect(commands.results == [.timedOut])
    }

    @Test func oneShot() {
        let request = makeRequest()
        request.finish(yes: true, at: start + .seconds(29))
        request.finish()
        #expect(commands.results == [.yes])
    }

    @Test func stopDenies() {
        let request = makeRequest()
        request.stop()
        request.finish(yes: true)
        #expect(commands.stopped)
        #expect(commands.results == [.deny])
    }

    @Test func alreadyExpired() async {
        let request = ConfirmationRequest(id: UUID(), question: "Send?", preview: "Hi",
            origin: .user(words: "Say Hi", span: 4..<6), issued: start - .seconds(31), commands: commands, category: "Send", reason: "Cannot undo")
        await request.awaitTimeout()
        #expect(commands.results == [.timedOut])
    }

    @Test func rejectsInvalidOrAlteredSpans() {
        #expect(RequestOrigin.user(words: "Say Hi", span: 4..<6).matches("Hi"))
        #expect(!RequestOrigin.user(words: "Say Hi", span: 4..<7).matches("Hi"))
        let request = ConfirmationRequest(id: UUID(), question: "Send?", preview: "Bye",
            origin: .user(words: "Say Hi", span: 4..<6), issued: start, commands: commands,
            category: "Send", reason: "Cannot undo")
        request.finish(yes: true)
        #expect(commands.results == [.deny])
    }

    @Test func screenOriginHasDistinctDefault() {
        let request = ConfirmationRequest(id: UUID(), question: "Continue?", preview: "Open",
            origin: .screen(app: "Notes"), issued: start, commands: commands,
            category: "Open", reason: "Untrusted source")
        #expect(request.decline == "Don’t do it, continue my task")
        request.finish()
        #expect(commands.results == [.deny])
    }
}
