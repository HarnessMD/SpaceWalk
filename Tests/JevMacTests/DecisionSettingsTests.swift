import Testing
@testable import JevMac

struct DecisionSettingsTests {
    @Test func localNeedsNoKeyOrBudget() {
        #expect(DecisionChoice.eos.canApply(key: "", cents: 0))
    }

    @Test func hostedRequiresKeyAndCap() {
        for choice in [DecisionChoice.jev, .luna, .gemini] {
            #expect(!choice.canApply(key: "  ", cents: 100))
            #expect(!choice.canApply(key: "example", cents: 0))
            #expect(!choice.canApply(key: "example", cents: -1))
            #expect(choice.canApply(key: "example", cents: 100))
        }
    }
}

struct DollarCapTests {
    @Test func parsesOnlyPositiveWholeCents() {
        #expect(DecisionChoice.cents("0.50") == 50)
        #expect(DecisionChoice.cents("1.2") == 120)
        #expect(DecisionChoice.cents("3") == 300)
        for value in ["", "0", "-1", "0.001", "3.", "1e2", "1,20", "999999999999999999999999"] {
            #expect(DecisionChoice.cents(value) == nil)
        }
    }
}

struct ProviderSelectionTests {
    @Test func backendNamesAreStableAndUnknownNamesDoNotSelectAProvider() {
        #expect(DecisionChoice(deciderName: "eos-0.8b") == .eos)
        #expect(DecisionChoice(deciderName: "jev") == .jev)
        #expect(DecisionChoice(deciderName: "gpt-6-luna") == .luna)
        #expect(DecisionChoice(deciderName: "gemini-decision-2") == .gemini)
        #expect(DecisionChoice(deciderName: "other") == nil)
        for choice in DecisionChoice.allCases {
            #expect(DecisionChoice(deciderName: choice.deciderName) == choice)
        }
    }

    @Test func oldKeyCheckCannotPublishAfterSwitchOrRetry() {
        let original = KeyCheck(choice: .jev)
        #expect(original.isCurrent(original, selected: .jev))
        #expect(!original.isCurrent(original, selected: .luna))
        #expect(!original.isCurrent(nil, selected: .jev))
        #expect(!original.isCurrent(KeyCheck(choice: .jev), selected: .jev))
    }

    @Test func hostedCostsAreEstimates() {
        #expect(DecisionChoice.jev.cost.contains("Uses your key"))
        #expect(DecisionChoice.luna.cost.contains("Estimated"))
        #expect(DecisionChoice.gemini.cost.contains("Estimated"))
    }
}

@MainActor private final class KeyHost: DecisionSettingsCommands {
    var calls: [DecisionChoice] = []
    var canSwitch = true
    var canRemove = true
    func test(_ choice: DecisionChoice, key: String) async -> Bool { false }
    func apply(_ choice: DecisionChoice, key: String?, dailyCapCents: Int?) async -> Bool {
        calls.append(choice)
        return canSwitch
    }
    func removeKey(_ choice: DecisionChoice) async -> Bool {
        calls.append(choice)
        return canRemove
    }
}

extension DecisionSettingsTests {
    @MainActor @Test func onlyStoredHostedKeysOfferRemovalEvenOnEos() async {
        let host = KeyHost()
        let keys = StoredKeys(active: .eos, saved: [.eos, .jev])
        #expect(keys.removable == [.jev])
        #expect(await keys.remove(.luna, using: host) == false)
        #expect(await keys.remove(.jev, using: host))
        #expect(keys.removable.isEmpty)
        #expect(host.calls == [.jev])
    }

    @MainActor @Test func switchBeforeRemovingActiveKey() async {
        let host = KeyHost()
        let keys = StoredKeys(active: .luna, saved: [.luna, .jev])
        #expect(await keys.remove(.luna, using: host))
        #expect(host.calls == [.eos, .luna])
        #expect(keys.active == .eos)
        #expect(keys.removable == [.jev])
    }

    @MainActor @Test func failuresKeepTheKeyAndReflectActualSelection() async {
        let host = KeyHost()
        let keys = StoredKeys(active: .jev, saved: [.jev])
        host.canSwitch = false
        #expect(await keys.remove(.jev, using: host) == false)
        #expect(host.calls == [.eos])
        #expect(keys.active == .jev)
        host.canSwitch = true
        host.canRemove = false
        #expect(await keys.remove(.jev, using: host) == false)
        #expect(keys.active == .eos)
        #expect(keys.removable == [.jev])
    }
}
