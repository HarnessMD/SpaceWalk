import Foundation

/// One step of a plan: a catalog workflow and its slots.
public struct PlanStep: Sendable, Equatable, Codable {
    public var id: String
    public var slots: [String: String]
    public init(id: String, slots: [String: String] = [:]) { self.id = id; self.slots = slots }

    /// A step no catalog workflow covers: the user's own words in `text`, put to the decider as a request of its own.
    public static let freeId = "free"
    public static func free(_ text: String) -> PlanStep { PlanStep(id: freeId, slots: ["text": text]) }
}

/// What a planner may know about the screen. Ours, never the screen's text.
public struct ScreenSummary: Sendable, Equatable {
    public var app: String
    public var bundleId: String
    public var host: String?
    public var editableFocus: Bool

    public init(app: String, bundleId: String, host: String? = nil, editableFocus: Bool = false) {
        self.app = app; self.bundleId = bundleId; self.host = host; self.editableFocus = editableFocus
    }

    public init(_ c: ScreenContext) { self.init(app: c.appName, bundleId: c.bundleId, host: c.host, editableFocus: c.editableFocus) }
}

/// Picks workflow steps for a request from the router's shortlist. An empty plan means "none of these":
/// the request goes on to the usual path. A planner must only return ids from the shortlist.
public protocol Planner: Sendable {
    var name: String { get }
    func plan(_ request: String, shortlist: Route, screen: ScreenSummary) async throws -> [PlanStep]
    /// The steps as they are known, so the first runs while the rest are planned. Default: `plan`, all at once.
    func stream(_ request: String, shortlist: Route, screen: ScreenSummary) -> AsyncThrowingStream<PlanStep, Error>
    /// A new plan for what is left of `request`, from a fresh look: `verified` ran and held, `missed` did not, twice.
    /// Default: `plan` again, less the steps that verified; nothing when it would start with the step that missed.
    func replan(_ request: String, verified: [PlanStep], missed: PlanStep, shortlist: Route, screen: ScreenSummary) async throws -> [PlanStep]
}

extension Planner {
    public func stream(_ request: String, shortlist: Route, screen: ScreenSummary) -> AsyncThrowingStream<PlanStep, Error> {
        AsyncThrowingStream { c in
            let task = Task {
                do {
                    for step in try await plan(request, shortlist: shortlist, screen: screen) { c.yield(step) }
                    c.finish()
                } catch { c.finish(throwing: error) }
            }
            c.onTermination = { _ in task.cancel() }
        }
    }

    public func replan(_ request: String, verified: [PlanStep], missed: PlanStep, shortlist: Route, screen: ScreenSummary) async throws -> [PlanStep] {
        var steps = try await plan(request, shortlist: shortlist, screen: screen)
        for done in verified where steps.first == done { steps.removeFirst() }
        return steps.first == missed ? [] : steps
    }
}

/// The planner until a model is plugged in: the confident rule match, or nothing.
public struct RulePlanner: Planner {
    public init() {}
    public var name: String { "rules" }
    public func plan(_ request: String, shortlist: Route, screen: ScreenSummary) async throws -> [PlanStep] {
        guard let rule = shortlist.rule else { return [] }
        return [PlanStep(id: rule.id, slots: rule.slots)]
    }
}

extension Route {
    /// A plan is only taken when every step is on the shortlist with all of its slots: a planner cannot add a workflow.
    func accepts(_ plan: [PlanStep], catalog: WorkflowCatalog, request: String? = nil) -> Bool {
        !plan.isEmpty && plan.allSatisfy { accepts($0, catalog: catalog, request: request) }
    }

    /// One step, as it streams in. A free step must quote the request: its words are the user's, never a planner's.
    func accepts(_ step: PlanStep, catalog: WorkflowCatalog, request: String?) -> Bool {
        if step.id == PlanStep.freeId {
            guard let text = step.slots["text"].map(Self.plain), !text.isEmpty, let request else { return false }
            return Self.plain(request).contains(text)
        }
        return shortlist.contains { $0.id == step.id } && Set(step.slots.keys).isSuperset(of: catalog[step.id]?.slotNames ?? ["?"])
    }

    private static func plain(_ s: String) -> String {
        s.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ")
    }

    /// Whether this plan is exactly the rule match, for the timeline's tier.
    func isRule(_ plan: [PlanStep]) -> Bool {
        guard let rule, plan.count == 1 else { return false }
        return plan[0] == PlanStep(id: rule.id, slots: rule.slots)
    }
}
