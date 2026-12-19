import Foundation

/// A fresh scope for each request. Never retain a Pick, Observation or transcript in history.
public enum HistoryScope {
    @TaskLocal public static var request: UUID?
}

public protocol ActionHistory: Sendable {
    /// nil delegates an unmatched command to the normal front-app workflow.
    func recover(_ command: RecoveryCommand, interrupted: UUID?, runner: ActionRunner, mark: Int) async -> String?
    func prepare(_ action: Action, on screen: Observation) async
    func finish(_ action: Action, result: ExecutionOutcome, change: SettingChange) async
}
