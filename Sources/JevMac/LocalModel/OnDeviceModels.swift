import Foundation
import JevCore
import Synchronization

/// The trained on-device models the panel uses, found and warmed at launch.
///
/// Without the picker's files nothing here exists and the app behaves as it did before. With them, the picker loads
/// in the background; requests can wait briefly without blocking launch.
public enum OnDeviceModels {
    /// The picker and, when its runtime is installed too, the planner. Nil picker: no model on this Mac.
    public static func installed(apps: [Config.AppEntry] = [], log: RunLog? = nil) -> (picker: (any CommandPicker)?, planner: (any Planner)?) {
        let config = PickerConfig.resolve()
        // A development launch with an alternate model must never evict the installed copies.
        if config == PickerConfig.resolve(environment: [:]) {
            Task.detached(priority: .utility) { try? CoreMLCommandPicker.pruneCache(config) }
        }
        guard config.isInstalled else { return (nil, nil) }
        let picker = WarmingPicker(config: config, log: log)
        var modelLog: LocalModelLog?
        if let log { modelLog = { event, fields in log.log(event, fields) } }
        let planner = LocalModelPlanner.installed(picker: picker, apps: apps, log: modelLog)
        if let planner { Task.detached(priority: .utility) { await planner.prewarm() } }
        return (picker, planner)
    }
}

/// The Core ML picker, loaded and run once on a background task when made. `pick` throws until it is ready.
public final class WarmingPicker: CommandPicker, Sendable {
    public let name = "picker"
    private let loaded = Mutex<Result<CoreMLCommandPicker, Error>?>(nil)

    public struct NotReady: Error {}
    public var isLoading: Bool { loaded.withLock { $0 == nil } }

    public init(config: PickerConfig, log: RunLog? = nil) {
        Task.detached(priority: .userInitiated) { [self] in
            let start = Mono.now()
            // CPU avoids Neural Engine preparation on launch. Screen encoders are optional.
            let result: Result<CoreMLCommandPicker, Error>
            do { result = .success(try await CoreMLCommandPicker.forLaunch(config)) }
            catch { result = .failure(error) }
            if case .success(let picker) = result { picker.prewarm() }
            self.loaded.withLock { $0 = result }
            switch result {
            case .success(let picker):
                log?.log("picker_load", ["ms": .number(((Mono.now() - start) * 1000).rounded()), "model_ms": .number(picker.loadMs.rounded()),
                                         "ids": .number(Double(picker.schema.ids.count))])
                Task.detached(priority: .utility) { picker.loadClicks(config) }
            case .failure(let error):
                log?.log("picker_load", ["error": .string(String(describing: error).prefix(200).description)])
            }
        }
    }

    public var schema: PickerSchema {
        if case .success(let picker) = loaded.withLock({ $0 }) { return picker.schema }
        return PickerSchema(ids: [], tags: [], maxLength: 48, threshold: PickerPolicy.threshold)
    }

    public func pick(_ text: String) throws -> PickerResult {
        switch loaded.withLock({ $0 }) {
        case .success(let picker): return try picker.pick(text)
        case .failure(let error): throw error
        case nil: throw NotReady()
        }
    }

    public func prepareClicks(_ elements: [Element]) {
        if case .success(let picker) = loaded.withLock({ $0 }) { picker.prepareClicks(elements) }
    }

    public func click(_ request: String, elements: [Element]) -> String? {
        guard case .success(let picker) = loaded.withLock({ $0 }) else { return nil }
        return picker.click(request, elements: elements)
    }

    public func prewarm() {}
}
