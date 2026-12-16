/// Where a fresh user instruction goes once the runner is ready for it. Phase 3's loop (Jim)
/// fills this in. The host has already resumed the runner and started a new task (the app pin
/// is cleared) before it calls `replan`. The instruction is the user's own words, never screen text.
public protocol Replanning: Sendable {
    func replan(_ instruction: String) async
}
