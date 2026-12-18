import Foundation

/// Runs catalog workflows by id. A registry turns a workflow id and its slots into the one step to take on
/// this screen; the step then goes through the gated runner like every other.
///
/// Slot keys are the catalog's slot names. Text slots hold the user's words as said; typed slots a canonical
/// value: ordinals as digits or "last", directions as "next", "previous", "up", "down", edges as "top" or
/// "bottom", states as "on" or "off", a hostname as "github.com", dates as "2026-12-18" and times as ISO 8601
/// in the local time zone.
public protocol WorkflowRegistry: Sendable {
    /// The step for this workflow on this screen, or nil when this registry does not run it here.
    func candidate(id: String, slots: [String: String], on screen: Observation) -> Candidate?
    /// The same, inside a plan: `refs` holds what the steps before verified (the app and tab they left in front).
    /// Default: the step without them.
    func candidate(id: String, slots: [String: String], refs: PlanReferences, on screen: Observation) -> Candidate?
}

extension WorkflowRegistry {
    public func candidate(id: String, slots: [String: String], refs: PlanReferences, on screen: Observation) -> Candidate? {
        candidate(id: id, slots: slots, on: screen)
    }
}

public enum WorkflowRegistries {
    /// The registries the app runs workflows through. Packs add theirs here.
    public static let standard: [any WorkflowRegistry] = [BrowserEditRegistry(), PIMRegistry(), SystemRegistry()]

    /// Workflows the router hands to the routes that already run them (app opening and quitting, Finder places,
    /// files, the Google and YouTube shortcuts, music). A rule match for these changes nothing but the
    /// timeline's tier.
    public static let localRoutes: Set<String> = [
        "app.open", "app.switch", "app.quit", "file.place", "file.folder", "file.open", "file.photo",
        "google.search", "google.first", "google.lucky", "yt.search", "yt.play", "yt.channel", "yt.popular", "yt.top", "yt.views", "yt.first",
        "spotify.play", "spotify.pause", "spotify.resume", "spotify.next", "spotify.previous",
    ]
}

extension Array where Element == any WorkflowRegistry {
    func candidate(id: String, slots: [String: String], refs: PlanReferences = PlanReferences(), on screen: Observation) -> Candidate? {
        for registry in self { if let c = registry.candidate(id: id, slots: slots, refs: refs, on: screen) { return c } }
        return nil
    }
}

extension BrowserEditRegistry: WorkflowRegistry {}
extension PIMRegistry: WorkflowRegistry {}
extension SystemRegistry: WorkflowRegistry {}
