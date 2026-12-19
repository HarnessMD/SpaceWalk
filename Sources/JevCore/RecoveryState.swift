/// In-memory only. Retire the entire active clause before dispatch, even if
/// the runner is interrupted before it can report whether input landed.
struct RecoveryState {
    private var request = ""
    private var remaining: [String] = []
    private var active = false
    private var unsafe = false
    private var failed: String?
    private var stopped: String?
    private(set) var more: Action?

    mutating func begin(_ raw: String) {
        failed = nil
        stopped = nil
        request = raw
        unsafe = !StepRunner.repeatable(raw.lowercased()) || !LockedListGate.labelCategories(raw).isEmpty
        stage([raw][...])
    }

    mutating func stage(_ parts: ArraySlice<String>) {
        remaining = Array(parts)
        active = true
    }

    mutating func attempt(_ action: Action, irreversible: Bool) {
        if active && !remaining.isEmpty { remaining.removeFirst() }
        active = false
        unsafe = unsafe || irreversible
        switch action {
        // A dispatch may insert text even when verification later fails.
        case .typeText, .workflow(.type), .workflow(.dictate), .workflow(.fill),
             .workflow(.paste), .systemWorkflow(.plain): unsafe = true
        case .menuItem, .pressEnter, .clickElement, .pim, .workflow(.button), .workflow(.link): unsafe = true
        default: break
        }
    }

    mutating func remember(_ action: Action) {
        switch action {
        case .scroll, .workflow(.scroll), .workflow(.edge), .systemWorkflow(.adjust), .systemWorkflow(.volume):
            more = action
        default: break
        }
    }

    mutating func finish(_ end: TypedLoop.End) {
        switch end {
        case .cancelled: stopped = remaining.isEmpty ? nil : remaining.joined(separator: " then ")
        case .failed, .timedOut, .tooSlow, .missingTarget, .stuck, .unreadable, .undecided,
             .unchanged, .repeated, .tooManySteps, .closeUnavailable, .needsVision:
            failed = unsafe ? nil : request
        default: break
        }
    }

    mutating func take(_ command: RecoveryCommand) -> String? {
        switch command {
        case .retry:
            defer { failed = nil }
            return failed
        case .carryOn:
            defer { stopped = nil }
            return stopped
        default: return nil
        }
    }
}
