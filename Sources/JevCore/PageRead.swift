import Foundation

/// Scoped to the observation. Never recorded in a snapshot or a log.
public enum PageRead {
    @TaskLocal public static var request: String?

    /// A known page label takes precedence over parsing a spoken request.
    @TaskLocal public static var target: String?
}
