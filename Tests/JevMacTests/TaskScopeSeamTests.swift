import Testing
import JevCore
@testable import JevMac

struct TaskScopeSeamTests {
    @Test func theTaskScopeIsNeverSpoken() {
        for v in [WindowVisibility.front, .covered, .unknown] {
            #expect(Speaker.phrase(for: .taskScope(app: "Notes", visibility: v)) == nil)
        }
    }

    @Test func visibilityKeepsItsNamesForLogs() {
        #expect(WindowVisibility.allRawValues == ["front", "covered", "unknown"])
    }
}

private extension WindowVisibility {
    static var allRawValues: [String] { [Self.front, .covered, .unknown].map(\.rawValue) }
}
