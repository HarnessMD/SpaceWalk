import AppKit
import Foundation
import SwiftUI
import Testing
@testable import JevCore
@testable import JevMac

/// God's --panel card, item 2: the runner asks, Darrell's card answers. Only Yes approves; No,
/// Stop all and the runner's deadline all end the question, and a late tap does nothing.
@MainActor
struct CardConfirmerTests {
    static func request() -> JevCore.ConfirmationRequest {
        JevCore.ConfirmationRequest(category: .send, reason: "It sends a message.", preview: "Send", origin: .screen(app: "Mail"),
                                    issuedAt: Mono.now(), app: "Mail", actionKind: .click)
    }

    /// Starts the runner's question and waits until the card is up.
    func asking(_ host: CardConfirmer, _ r: JevCore.ConfirmationRequest = request()) async -> Task<ConfirmationAnswer, Never> {
        let asker = host.asker
        let t = Task { await asker.confirm(r) }
        for _ in 0..<200 where host.card?.id != r.id { await Task.yield() }
        return t
    }

    @Test func yesApprovesOnceAndTheCardGoes() async {
        let host = CardConfirmer(timeoutMs: 30_000)
        let r = Self.request()
        let t = await asking(host, r)
        #expect(host.card?.id == r.id, "the card keeps the request's id")
        host.card?.finish(yes: true)
        #expect(await t.value == .yes)
        #expect(host.card == nil)
    }

    @Test func noIsTheDefault() async {
        let host = CardConfirmer(timeoutMs: 30_000)
        let t = await asking(host)
        host.card?.finish()   // the default button, or the card closing
        #expect(await t.value == .no)
        #expect(host.card == nil)
    }

    @Test func stopAllStopsTheTaskAndAnswersNo() async {
        let host = CardConfirmer(timeoutMs: 30_000)
        final class Flag { var on = false }
        let stopped = Flag()
        host.onStopAll = { stopped.on = true }
        let t = await asking(host)
        host.card?.stop()
        #expect(await t.value == .no)
        #expect(stopped.on)
    }

    @Test func theRunnersDeadlineTakesTheCardAwayAndALateTapDoesNothing() async {
        let host = CardConfirmer(timeoutMs: 30_000)
        let r = Self.request()
        let t = await asking(host, r)
        t.cancel()   // the runner stopped waiting: its deadline lapsed
        #expect(await t.value == .timedOut)
        for _ in 0..<50 where host.card != nil { await Task.yield() }
        #expect(host.card == nil)
        host.resolve(id: r.id, decision: .yes)   // too late: nothing waits on this id
        #expect(host.card == nil)
    }

    @Test func aStaleCardCannotDismissANewerOne() async {
        let host = CardConfirmer(timeoutMs: 30_000)
        let first = Self.request()
        let t1 = await asking(host, first)
        let second = Self.request()
        let t2 = await asking(host, second)
        #expect(await t1.value == .no, "a second question ends the first with No")
        host.resolve(id: first.id, decision: .no)   // the old card disappearing
        #expect(host.card?.id == second.id)
        host.card?.finish(yes: true)
        #expect(await t2.value == .yes)
    }

    @Test func closingAnswersAnOpenQuestionNo() async {
        let host = CardConfirmer(timeoutMs: 30_000)
        let t = await asking(host)
        host.retire()
        #expect(await t.value == .no)
        #expect(host.card == nil)
    }

    /// Darrell's teardown case: a card change that runs after `close` (one queued before it,
    /// or a new question) shows nothing, and a question asked after close is No at once.
    /// No window is ever made.
    @Test func aClosedWindowShowsNothingAndLaterQuestionsAreNo() async {
        let host = CardConfirmer(timeoutMs: 30_000)
        let window = CardWindow(cards: host, below: nil)   // armed; nothing to show yet
        window.close()
        #expect(await host.asker.confirm(Self.request()) == .no, "no window: never wait invisibly")
        #expect(host.card == nil)
        for _ in 0..<20 { await Task.yield() }
        #expect(window.shown == 0)
    }

    /// CardWindow measures each card with a host that is never put in a window. Making and
    /// dropping that host must not answer the question (Darrell, #84).
    @Test func measuringTheCardDoesNotAnswerIt() async {
        let host = CardConfirmer(timeoutMs: 30_000)
        let r = Self.request()
        let t = await asking(host, r)
        guard let card = host.card else { Issue.record("no card"); return }
        do {
            let measure = NSHostingView(rootView: ConfirmationCard(request: card).frame(width: CardWindow.width))
            #expect(measure.fittingSize.height > 0)
        }
        for _ in 0..<20 { await Task.yield() }
        #expect(card.decision == nil)
        #expect(host.card?.id == r.id, "the same question is still open")
        card.finish(yes: true)
        #expect(await t.value == .yes)
    }
}
