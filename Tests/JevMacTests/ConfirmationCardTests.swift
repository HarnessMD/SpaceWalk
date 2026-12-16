import Foundation
import JevCore
import Testing
@testable import JevMac

@MainActor private final class Decisions: ConfirmationCommands {
    var results: [ConfirmationAnswer] = []
    var ids: [UUID] = []
    var stopped = false
    func resolve(id: UUID, decision: ConfirmationAnswer) {
        ids.append(id)
        results.append(decision)
    }
    func stopAll() { stopped = true }
}

@MainActor struct ConfirmationCardTests {
    // Whole seconds keep deadline subtraction exact before the countdown rounds up.
    let start = Mono.now().rounded(.down)
    private let commands = Decisions()

    private func makeRequest(preview: String = "Hi", age: TimeInterval = 0) -> ConfirmationCardModel {
        let request = ConfirmationRequest(category: .send, reason: "Cannot undo", preview: preview,
            origin: .userWords(text: "Say Hi", span: 1..<2), issuedAt: start - age, app: "Messages", actionKind: .type)
        return ConfirmationCardModel(request: request, commands: commands)
    }

    @Test func countdownAndLateClick() {
        let request = makeRequest(age: 4)
        #expect(request.remaining(at: start) == 26)
        #expect(request.remaining(at: start + 25.999) == 1)
        #expect(request.remaining(at: start + 26) == 0)
        request.finish(yes: true, at: start + 26)
        #expect(commands.results == [.timedOut])
    }

    @Test func categoryOverridesTheUnderlyingGesture() {
        let request = makeRequest()
        #expect(request.question == "Send this in Messages?")
        #expect(request.approve == "Send")
        #expect(request.decline == "Don’t send")
    }

    @Test func unknownAppOmitsLocation() {
        for app in ["", "?", "  ", " ? "] {
            let core = ConfirmationRequest(category: .send, reason: "Cannot undo", preview: "Hi",
                origin: .userWords(text: "Say Hi", span: 1..<2), issuedAt: start, app: app, actionKind: .type)
            #expect(core.cardWording.question == "Send this?")
        }
    }

    @Test func usesTheRunnerTimeoutIncludingFractionalSeconds() {
        var timing = ActionRunner.Timing()
        timing.confirmTimeoutMs = 1250
        let core = ConfirmationRequest(category: .delete, reason: "Cannot undo", preview: "Report",
            origin: .screen(app: "Finder"), issuedAt: start, app: "Finder", actionKind: .click)
        let request = ConfirmationCardModel(request: core, commands: commands, timing: timing)
        #expect(request.question == "Delete this in Finder?")
        #expect(request.approve == "Delete anyway")
        #expect(request.decline == "Don’t delete, continue my task")
        #expect(request.remaining(at: start) == 2)
        #expect(request.remaining(at: start + 1.249) == 1)
        request.finish(yes: true, at: start + 1.25)
        #expect(commands.results == [.timedOut])
    }

    @Test func oneShot() {
        let request = makeRequest()
        request.finish(yes: true, at: start + 29)
        request.finish()
        #expect(commands.results == [.yes])
        #expect(commands.ids == [request.id])
    }

    @Test func stopDenies() {
        let request = makeRequest()
        request.stop()
        request.finish(yes: true)
        #expect(commands.stopped)
        #expect(commands.results == [.no])
    }

    @Test func alreadyExpired() async {
        await makeRequest(age: 31).awaitTimeout()
        #expect(commands.results == [.timedOut])
    }

    @Test func verifiesTokenRangesWithoutNormalizingUserText() {
        typealias Origin = ConfirmationRequest.Origin
        #expect(Origin.userWords(text: "Say Hi", span: 1..<2).matches("Hi"))
        #expect(Origin.userWords(text: "openx.com", span: 1..<2).matches("x.com"))
        #expect(Origin.userWords(text: "Say 👋  there", span: 1..<3).matches("👋  there"))
        #expect(!Origin.userWords(text: "Say 👋  there", span: 1..<3).matches("👋 there"))
        #expect(!Origin.userWords(text: "Say Hi", span: 1..<3).matches("Hi"))
        #expect(Origin.userWords(text: "Hi", span: 0..<1).matches("Hi"))
        #expect(!Origin.userWords(text: "Hi", span: 0..<1).matches("Bye"))
        makeRequest(preview: "Bye").finish(yes: true)
        #expect(commands.results == [.no])
    }

    @Test func screenOriginHasDistinctDefault() {
        let core = ConfirmationRequest(category: .highRisk, reason: "Untrusted source",
            preview: "https://example.org", origin: .screen(app: "Notes"), issuedAt: start, app: "Safari", actionKind: .openLink)
        let request = ConfirmationCardModel(request: core, commands: commands)
        #expect(request.question == "Open this link?")
        #expect(request.id == core.id)
        #expect(request.preview == core.preview)
        #expect(request.reason == core.reason)
        #expect(request.category == "High risk")
        #expect(request.origin == core.origin)
        #expect(request.approve == "Open anyway")
        #expect(request.decline == "Don’t open, continue my task")
        request.finish()
        #expect(commands.results == [.no])
    }
}
