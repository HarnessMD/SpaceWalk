import Synchronization

/// Populated at the point of mutation, while Control Center is still open.
public final class SettingChange: Sendable {
    @TaskLocal public static var current: SettingChange?
    private let pair = Mutex<(SystemWorkflow, SystemWorkflow)?>(nil)
    public init() {}
    public var values: (SystemWorkflow, SystemWorkflow)? { pair.withLock { $0 } }
    public func record(_ old: SystemWorkflow, _ new: SystemWorkflow) {
        if old != new { pair.withLock { $0 = (old, new) } }
    }
}
