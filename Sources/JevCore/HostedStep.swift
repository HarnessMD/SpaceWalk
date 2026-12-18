import Foundation
import Synchronization

/// Each hosted call gets four seconds. The one-second end-to-end target is for logging only.
final class HostedStep: Sendable {
    @TaskLocal static var current: HostedStep?
    @TaskLocal static var localStep = false

    let input: Double
    private struct Timing {
        var decision: Double?
        var action: Double?
        var missed = false
    }
    private let timing = Mutex(Timing())
    init(input: Double) { self.input = input }

    static let timeoutMs = 4000

    func started(at: Double) {
        timing.withLock { if $0.action == nil { $0.action = at } }
    }

    func record(in log: RunLog?) {
        let t = timing.withLock { $0 }
        log?.recordHostedStep(decision: t.decision.map { ($0 - input) * 1000 },
                              action: t.action.map { ($0 - input) * 1000 },
                              missed: t.missed || (t.action ?? t.decision ?? input) - input > 1)
    }

    /// A task group would wait for an uncooperative transport to finish after cancellation.
    /// Only the first result is consumed. Neither child can dispatch an action.
    func decide(_ decider: any Decider, _ batch: DecisionBatch) async throws -> StepDecisions {
        let deadline = Mono.now() + Double(Self.timeoutMs) / 1000
        let timeout = DeciderError.timedOut(afterMs: Self.timeoutMs)
        do {
            let (stream, continuation) = AsyncThrowingStream<StepDecisions, Error>.makeStream()
            let call = Task {
                do {
                    try Task.checkCancellation()
                    let answer = try await Self.$current.withValue(self) { try await decider.decide(batch) }
                    continuation.yield(answer)
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            let timer = Task {
                try await Task.sleep(for: .seconds(max(0, deadline - Mono.now())))
                continuation.finish(throwing: timeout)
            }
            defer { call.cancel(); timer.cancel() }
            var iterator = stream.makeAsyncIterator()
            guard let answer = try await iterator.next(), !Task.isCancelled else { throw DeciderError.cancelled }
            let at = Mono.now()
            timing.withLock { $0.decision = at }
            return answer
        } catch {
            if !Task.isCancelled {
                if case DeciderError.timedOut = error { timing.withLock { $0.missed = true } }
                else if Mono.now() >= deadline { timing.withLock { $0.missed = true } }
            }
            throw error
        }
    }
}
