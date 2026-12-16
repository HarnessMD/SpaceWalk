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
