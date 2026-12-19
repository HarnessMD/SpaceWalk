import Foundation
import JevCore
import JevMac

/// `jev-cua ask "<request>" [--models-dir D]`
/// One request down the same path as the agent panel (`TypedPanel`, `PanelHost.submit`) with the real
/// screen and the local model, without the panel's window. Always a dry run: nothing is sent. It fails
/// unless the model was asked or the panel recognized an entirely local recovery command.
enum Ask {
    @MainActor
    static func run(_ args: Args) async throws {
        guard let words = args.positional.first, !words.isEmpty else { throw UsageError("usage: jev-cua ask \"<request>\" [--models-dir D]") }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let log = try RunLog(runsRoot: cwd.appending(path: "runs"), redact: args.flag("redact"))
        defer { log.close() }
        let model = FluidUseDecision2Backend(model: .eos, modelsRootDirectory: Run.resolveModelsDirectory(args))
        if let command = RecoveryCommand.parse(words) {
            let panel = TypedPanel(perception: MacPerception(log: log), decider: EosDecider(backend: model),
                                   inner: nil, dryRun: true, log: log)
            panel.host.submit(words)
            await panel.host.pending?.value
            await panel.host.sync()
            guard log.summary?.decisions.isEmpty != false else { throw UsageError("Unexpected model decision") }
            if command == .stop, await panel.host.runner.state == .stopped {
                print("Stopped.")
                return
            }
            guard let line = panel.host.notice, line.hasPrefix("Dry run") else {
                throw UsageError("Expected a local recovery decision")
            }
            print(line)
            return
        }
        guard model.installedSnapshotDirectory() != nil else { throw UsageError("the local model isn't installed; open SpaceWalk and choose Set up") }
        let began = Mono.now()
        try await model.prepare()
        print(String(format: "model ready in %.1f s", Mono.now() - began))

        let panel = TypedPanel(perception: MacPerception(log: log), decider: EosDecider(backend: model), inner: nil, apps: InstalledApps.entries(), dryRun: true, log: log)
        let asked = Mono.now()
        panel.host.submit(words)
        await panel.host.pending?.value
        await panel.host.sync()
        let decisions = log.summary?.decisions ?? [:]
        print(String(format: "%.1f s; decisions %@; log %@", Mono.now() - asked, decisions.map { "\($0.key) \($0.value)" }.sorted().joined(separator: ", "), log.directory.lastPathComponent))
        print(panel.host.notice ?? "(no plan)")
        guard decisions.contains(where: { $0.key != "typed_error" }) else { throw UsageError("the model gave no decision") }
    }
}
