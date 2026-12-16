import Testing
@testable import JevMac

struct DecisionSettingsTests {
    @Test func localNeedsNoKeyOrBudget() {
        #expect(DecisionChoice.eos.canApply(key: "", cents: 0))
    }

    @Test func hostedRequiresKeyAndCap() {
        for choice in [DecisionChoice.jev, .luna] {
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
