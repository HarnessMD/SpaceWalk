import AppKit
import Foundation
import JevCore
import JevMac

@main
enum Entry {
    /// Synchronous on purpose. An `async main` runs as one job on the main actor, and calling
    /// `NSApplication.run()` inside it kept that job alive forever: nothing else queued on the
    /// main actor (overlay updates, menu actions) ever ran. UI commands start their setup as a
    /// task and then enter the AppKit run loop from here; CLI commands run detached and park the
    /// main thread in `dispatchMain()` so main-actor work still drains.
    @MainActor
    static func main() {
        let argv = Array(CommandLine.arguments.dropFirst())

        // Launched by double-click or `open SpaceWalk.app`: no arguments, bundled. That is the app:
        // `run` with the agent panel. Until its four permissions are on it shows only the window that asks for them.
        // `--args --dry-run` (or SPACEWALK_DRY_RUN=1) is the same app that never acts: for development and test runs.
        var bundled = argv.isEmpty || argv == ["--dry-run"]
        #if AUDIO_FEED
        if argv.first == "--audio-feed" { bundled = true }
        #endif
        if bundled, Bundle.main.bundleIdentifier == BundleLaunch.bundleId {
            let home = BundleLaunch.home()
            FileManager.default.changeCurrentDirectoryPath(home.path)
            Env.confine(to: home)
            runUI {
                let gate = PermissionGate(), onboarding = OnboardingWindow(gate: gate)
                gate.start()
                try await Run.setup(Args(["run", "--panel"] + argv), permissions: (gate, onboarding))
            }
        }

        let args = Args(argv)
        // `open SpaceWalk.app --args ... --cwd <dir>`: LaunchServices starts the app at `/`, so the
        // project directory (dotenv, fixtures, runs) is passed explicitly (scripts/app-run.sh).
        if let cwd = args.string("cwd") { FileManager.default.changeCurrentDirectoryPath(cwd) }
        // `--jev-endpoint gateway|typesafe`: this run only, over JEV_ENDPOINT in .env (dotenv never
        // overrides a variable already set).
        if let endpoint = args.string("jev-endpoint") { setenv("JEV_ENDPOINT", endpoint, 1) }
        switch args.command ?? "doctor" {
        case "record-workflow": runUI { try await WorkflowWindow.open() }
        case "run": runUI { try await Run.setup(args) }
        case "ui-preview": runUI { try await UIPreview.run(args) }
        case "doctor-alert": runUI { await BundleLaunch.doctorAlert(); NSApplication.shared.terminate(nil) }
        case "help", "--help", "-h": print(Usage.text); exit(0)
        default:
            runCLI {
                switch args.command ?? "doctor" {
                case "doctor": try await Doctor.run(args)
                case "models": try await Models.run(args)
                case "speech-probe": try await SpeechProbe.run(args)
                case "lab": try await Lab.run(args)
                case "say": try await Say.run(args)
                case "ask": try await Ask.run(args)
                case "goal": try await Goal.run(args)
                case "goals": try await GoalsSuite.run(args)
                case "sessions": try await SessionsSuite.run(args)
                case "replay": try await ReplayCommand.run(args)
                case "recordings": try Recordings.report(args)
                case "trials": try await TrialsCommand.run(args)
                case "ax": try await AXCommand.run(args)
                case "perceive": try await PerceiveCommand.run(args)
                case "local-model": try await LocalModelCommand.run(args)
                case "picker-score": try await PickerScore.run(args)
                case "live-bench": try await LiveBench.run(args)
                case "brain-check": try await BrainCheck.run(args)
                case "brain-trial": try await BrainTrial.run(args)
                default:
                    print(Usage.text)
                    throw UsageError("unknown command: \(args.command ?? "")")
                }
            }
        }
    }

    /// Runs `body` as a main-actor task, then enters the AppKit run loop. Errors show a dialog.
    @MainActor
    static func runUI(_ body: @escaping @MainActor () async throws -> Void) -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        DecisionSettingsWindow.installStandardEditMenuIfNeeded()
        Task { @MainActor in
            do { try await body() } catch {
                FileHandle.standardError.write(Data("error: \(error)\n".utf8))
                await BundleLaunch.alert(title: "SpaceWalk could not start", text: "\(error)")
                exit(1)
            }
        }
        app.run()
        exit(0)
    }

    /// Runs `body` off the main thread and parks the main thread serving the main queue. Audio
    /// and speech runtimes can leave non-cancellable threads behind, so the task exits explicitly.
    static func runCLI(_ body: @escaping @Sendable () async throws -> Void) -> Never {
        Task.detached {
            do { try await body() } catch {
                FileHandle.standardError.write(Data("error: \(error)\n".utf8))
                exit(1)
            }
            fflush(stdout)
            exit(0)
        }
        dispatchMain()
    }
}

enum BundleLaunch {
    static let bundleId = "io.github.harnessmd.spacewalk"

    /// Where a double-clicked app keeps `.env` and `runs`: the project for `dist/SpaceWalk.app`, else its own
    /// folder in Application Support, so a copy in /Applications does not try to write to the disk's root.
    static func home(bundle: URL = Bundle.main.bundleURL) -> URL {
        let project = bundle.deletingLastPathComponent().deletingLastPathComponent(), files = FileManager.default
        if files.fileExists(atPath: project.appending(path: "Package.swift").path) { return project }
        let own = URL.applicationSupportDirectory.appending(path: "SpaceWalk")
        try? files.createDirectory(at: own, withIntermediateDirectories: true)
        return own
    }

    @MainActor
    static func alert(title: String, text: String) async {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: "OK")
        NSApplication.shared.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    /// The old first-launch behaviour, kept for `--cwd`-less debugging: `jev-cua doctor-alert`.
    @MainActor
    static func doctorAlert() async {
        let report = await DoctorReport.build(prompt: true)
        await alert(title: "jev-cua doctor", text: report.text)
    }
}
