/// Phase 3's loop (Jim) fills this in. The host calls it only once the runner is ready again.
public protocol Replanning: Sendable {
    /// A fresh instruction in the user's own words, never screen text. The host has already
    /// resumed the runner and started a new task (the app pin is cleared).
    func replan(_ instruction: String) async
    /// The user chose Resume after a takeover: plan the same task again from a fresh observation.
    /// The steps cancelled by the takeover stay cancelled.
    func continueTask() async
}

/// Preserve submission time across panel setup and a previous request winding down.
public enum RequestTiming {
    @TaskLocal public static var submitted: Double?
}
