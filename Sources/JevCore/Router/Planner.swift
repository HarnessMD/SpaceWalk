import Foundation

/// One step of a plan: a catalog workflow and its slots.
public struct PlanStep: Sendable, Equatable, Codable {
    public var id: String
    public var slots: [String: String]
    public init(id: String, slots: [String: String] = [:]) { self.id = id; self.slots = slots }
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
    func accepts(_ plan: [PlanStep], catalog: WorkflowCatalog) -> Bool {
        !plan.isEmpty && plan.allSatisfy { step in
            shortlist.contains { $0.id == step.id } && Set(step.slots.keys).isSuperset(of: catalog[step.id]?.slotNames ?? ["?"])
        }
    }

    /// Whether this plan is exactly the rule match, for the timeline's tier.
    func isRule(_ plan: [PlanStep]) -> Bool {
        guard let rule, plan.count == 1 else { return false }
        return plan[0] == PlanStep(id: rule.id, slots: rule.slots)
    }
}
