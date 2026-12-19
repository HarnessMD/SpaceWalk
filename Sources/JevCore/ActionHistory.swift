import Foundation

/// A fresh scope for each request. Never retain a Pick, Observation or transcript in history.
public enum HistoryScope {
    @TaskLocal public static var request: UUID?
}

public protocol ActionHistory: Sendable {
    func prepare(_ action: Action, on screen: Observation) async
    func finish(_ action: Action, result: ExecutionOutcome, change: SettingChange) async
}
