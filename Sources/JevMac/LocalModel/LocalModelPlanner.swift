import Foundation
import JevCore

/// The trained on-device planner (FunctionGemma 270M, 4-bit) behind the `Planner` protocol: for a request the picker
/// flagged as several steps, it picks one catalog workflow per step from the picker's shortlist.
///
/// The prompt is the one it was trained on (`PlannerPrompt`); its answer can only name ids on the shortlist (the
/// helper's constraint), and slot words it rewrote are moved back onto the request's own words, as in training.
public struct LocalModelPlanner: Planner {
    public var name: String { "local_planner" }
    private let model: any LocalModel
    /// The picker's schema: slot types, enum forms and the descriptions the prompt shows.
    private let schema: @Sendable () -> PickerSchema
    private let catalog: WorkflowCatalog
    private let apps: [Config.AppEntry]

    public init(model: any LocalModel, schema: @escaping @Sendable () -> PickerSchema, catalog: WorkflowCatalog = .shared, apps: [Config.AppEntry] = []) {
        self.model = model; self.schema = schema; self.catalog = catalog; self.apps = apps
    }

    /// The trained planner when its files and runtime are on this Mac; nil otherwise.
    public static func installed(picker: any CommandPicker, apps: [Config.AppEntry] = [], log: LocalModelLog? = nil) -> LocalModelPlanner? {
        let config = LocalModelConfig.resolve()
        guard config.firstMissing() == nil else { return nil }
        return LocalModelPlanner(model: HelperLocalModel(config: config, log: log), schema: { picker.schema }, apps: apps)
    }

    /// Starts the runtime and reads the prompt's fixed start once. Call at launch, off the main thread.
    public func prewarm() async {
        _ = try? await model.load()
        _ = try? await model.prewarm(prefix: PlannerPrompt.instruction + "\nWorkflows:\n")
    }

    public func plan(_ request: String, shortlist: Route, screen: ScreenSummary) async throws -> [PlanStep] {
        let ids = shortlist.shortlist.map(\.id)
        guard !ids.isEmpty else { return [] }
        _ = try await model.load()   // at once when it is loaded already
        let schema = schema()
        let prompt = PlannerPrompt.text(request, candidates: ids, schema: schema, catalog: catalog)
        let reply = try await model.generate(prompt: prompt, allowedIds: ids,
                                             options: LocalModelOptions(slots: PlannerPrompt.slotNames(ids, schema: schema, catalog: catalog),
                                                                        maxTokens: 128, maxSteps: 6))
        return Self.steps(reply.steps, request: request, schema: schema, catalog: catalog, resolver: SlotResolver(apps: apps))
    }

    /// The model's steps as plan steps: `none` ends the plan empty; a slot that cannot be read drops the plan.
    public static func steps(_ raw: [LocalModelStep], request: String, schema: PickerSchema, catalog: WorkflowCatalog, resolver: SlotResolver) -> [PlanStep] {
        var out: [PlanStep] = []
        for step in raw {
            guard step.id != "none", let entry = catalog[step.id] else { return [] }
            var slots: [String: String] = [:]
            for name in entry.slotNames {
                guard var said = step.slots[name] else { return [] }
                let type = entry.slotType(name) ?? "string"
                if PlannerSlots.copyTypes.contains(type) { said = PlannerSlots.snap(said, onto: request) }
                guard let value = PickerPolicy.canonical(said, id: entry.id, slot: name, type: type, schema: schema, resolver: resolver) else { return [] }
                slots[name] = value
            }
            out.append(PlanStep(id: entry.id, slots: slots))
        }
        return out
    }
}

/// Moving a slot value the planner wrote onto the request's own words (ml-train `swtrain/normalize.py` `snap`).
public enum PlannerSlots {
    /// Slot types whose value is words the person said.
    public static let copyTypes: Set<String> = ["string", "literal-text", "description", "contact", "filename", "folder-name", "place",
                                                "datetime", "date", "duration", "column-name", "recurrence"]

    /// The value if the request holds it; else the closest run of the request's words, if any is close enough.
    public static func snap(_ value: String, onto request: String, cutoff: Double = 0.5) -> String {
        let v = value.trimmingCharacters(in: .whitespaces)
        guard !v.isEmpty, !request.lowercased().contains(v.lowercased()) else { return v }
        let words = request.split(separator: " ").map(String.init)
        let n = max(1, v.split(separator: " ").count)
        var best: String?, bestScore = cutoff
        for size in Set([max(1, n - 1), n, n + 1]).sorted() where size <= words.count {
            for i in 0...(words.count - size) {
                let span = words[i..<(i + size)].joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: " ,.?!;:\"'"))
                let score = PickerPolicy.similarity(v.lowercased(), span.lowercased()) - 0.05 * Double(abs(size - n))
                if score > bestScore { best = span; bestScore = score }
            }
        }
        return best ?? v
    }
}
