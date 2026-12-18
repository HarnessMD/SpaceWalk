import Foundation
import Synchronization
import Testing
@testable import JevCore

@Suite struct StepRunnerTests {
    final class Calls: Sendable {
        let log = Mutex<[String]>([])
        let lists = Mutex<[String]>([])
        func add(_ s: String) { log.withLock { $0.append(s) } }
    }

    static func stream(_ steps: [PlanStep]) -> AsyncThrowingStream<PlanStep, Error> {
        AsyncThrowingStream { c in for s in steps { c.yield(s) }; c.finish() }
    }

    static let a = PlanStep(id: "web.new"), b = PlanStep(id: "web.visit", slots: ["domain": "github.com"]), c = PlanStep(id: "web.find", slots: ["query": "x"])

    @Test func runsEveryStepAndCarriesWhatVerified() async {
        let calls = Calls()
        let app = AppIdentity(name: "Safari", bundleId: "com.apple.Safari", pid: 7)
        let end = await StepRunner().run(Self.stream([Self.a, Self.b]), accept: { _ in true },
            execute: { step, refs, attempt in
                calls.add("\(step.id)#\(attempt) after \(refs.verified.map(\.id)) in \(refs.app?.name ?? "-")")
                return .verified(app: app, host: "github.com")
            }, replan: { _, _ in nil },
            checklist: { list in calls.lists.withLock { $0.append(list.line) } })
        #expect(end == .done)
        #expect(calls.log.withLock { $0 } == ["web.new#1 after [] in -", "web.visit#1 after [\"web.new\"] in Safari"])
        #expect(calls.lists.withLock { $0.last } == "2/2 ✓ web.new · ✓ web.visit")
    }

    @Test func retriesOnceThenReplansOnceThenFails() async {
        let calls = Calls()
        let end = await StepRunner().run(Self.stream([Self.a, Self.b]), accept: { _ in true },
            execute: { step, refs, attempt in
                calls.add("\(step.id)#\(attempt)")
                return step == Self.a ? .verified(app: nil, host: nil) : .missed(why: "unchanged")
            }, replan: { refs, missed in
                calls.add("replan after \(refs.verified.map(\.id)) missed \(missed.id)")
                return [Self.c]
            })
        #expect(calls.log.withLock { $0 } == ["web.new#1", "web.visit#1", "web.visit#2", "replan after [\"web.new\"] missed web.visit", "web.find#3", "web.find#4"])
        #expect(end == .failed(why: "step_unverified:web.find:unchanged", step: Self.c))
    }

    @Test func neverRepeatsASend() async {
        let calls = Calls()
        let send = PlanStep(id: "mail.send")
        let end = await StepRunner().run(Self.stream([send]), accept: { _ in true },
            execute: { step, _, attempt in calls.add("\(step.id)#\(attempt)"); return .missed(why: "unchanged") },
            replan: { _, _ in calls.add("replan"); return [send] })
        #expect(calls.log.withLock { $0 } == ["mail.send#1"])
        #expect(end == .failed(why: "no_retry:mail.send:unchanged", step: send))
    }

    @Test func startsTheFirstStepBeforeThePlanIsComplete() async {
        let calls = Calls()
        let (plan, more) = AsyncThrowingStream<PlanStep, Error>.makeStream()
        more.yield(Self.a)
        let end = await StepRunner().run(plan, accept: { _ in true },
            execute: { step, _, _ in
                calls.add(step.id)
                if step == Self.a { more.yield(Self.b); more.finish() }
                return .verified(app: nil, host: nil)
            }, replan: { _, _ in nil })
        #expect(end == .done)
        #expect(calls.log.withLock { $0 } == ["web.new", "web.visit"])
    }

    @Test func saysAStepInTheRulesWords() {
        #expect(RouterRule.say(id: "app.open", slots: ["app": "Notes"]) == "open Notes")
        #expect(RouterRule.say(id: "web.cycle", slots: ["direction": "previous"]) == "previous tab")
    }
}
