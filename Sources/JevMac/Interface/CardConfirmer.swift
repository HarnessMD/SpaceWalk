import Foundation
import Observation
// Not the whole module: JevCore's `Observation` would hide the Observation module's macros.
import protocol JevCore.Confirmer
import enum JevCore.ConfirmationAnswer
import struct JevCore.ConfirmationRequest

/// The host behind Darrell's confirmation card (god's --panel card, item 2). The runner asks
/// through `asker`, a JevCore `Confirmer`; the panel shows `card`; the card answers through
/// `ConfirmationCommands`.
///
/// - One card at a time, made once per request from the request itself. The card owns the
///   wording, the check against the user's words, and its countdown.
/// - Yes approves that step once. No, Stop all, closing the card and no answer all mean No.
/// - The deadline is the runner's (`Timing.confirmTimeoutMs`), and the card counts down the
///   same span. When it lapses the runner stops waiting and the card goes. A late tap is
///   ignored, because nothing waits on that id any more.
@MainActor @Observable
public final class CardConfirmer: ConfirmationCommands {
    /// The question on screen, or nil.
    public private(set) var card: ConfirmationCardModel?
    /// The Stop all button: stops the task. Set once the runner exists.
    @ObservationIgnored public var onStopAll: @MainActor () -> Void = {}
    @ObservationIgnored private var waiting: [UUID: CheckedContinuation<ConfirmationAnswer, Never>] = [:]
    @ObservationIgnored private let timeoutMs: Int
    /// Set by `retire`: the window is gone, so every later question is No at once.
    @ObservationIgnored private var retired = false

    /// - Parameter timeoutMs: the runner's `Timing.confirmTimeoutMs`, so both deadlines match.
    public init(timeoutMs: Int) { self.timeoutMs = timeoutMs }

    /// The runner's side: hand this to `ActionRunner(confirmer:)`.
    public nonisolated var asker: Asker { Asker(host: self) }

    public struct Asker: Confirmer {
        let host: CardConfirmer
        public func confirm(_ request: ConfirmationRequest) async -> ConfirmationAnswer {
            await host.ask(request)
        }
    }

    func ask(_ r: ConfirmationRequest) async -> ConfirmationAnswer {
        if retired { return .no }   // no window to show it in: never wait invisibly
        if let old = card { resolve(id: old.id, decision: .no) }   // never two at once
        let id = r.id
        card = ConfirmationCardModel(request: r, commands: self, timeoutMs: timeoutMs)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { c in
                if Task.isCancelled { c.resume(returning: .timedOut); clear(id); return }
                waiting[id] = c
            }
        } onCancel: {
            // The runner's deadline lapsed. The card holds this host strongly, so it goes too.
            Task { @MainActor in self.resolve(id: id, decision: .timedOut) }
        }
    }

    // MARK: ConfirmationCommands

    /// Exactly once per id: a stale card disappearing can't dismiss a newer one.
    public func resolve(id: UUID, decision: ConfirmationAnswer) {
        waiting.removeValue(forKey: id)?.resume(returning: decision)
        clear(id)
    }

    public func stopAll() { onStopAll() }

    /// A spoken "no": declines the card on screen, if there is one.
    public func decline() { if let card { resolve(id: card.id, decision: .no) } }

    /// Teardown, for good: every open question is answered No, the card goes, and any later
    /// question is No without waiting.
    public func retire() {
        retired = true
        for id in Array(waiting.keys) { resolve(id: id, decision: .no) }
        card = nil
    }

    private func clear(_ id: UUID) { if card?.id == id { card = nil } }
}
