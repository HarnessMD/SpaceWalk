import AppKit
import JevMac
import SwiftUI

/// End the agent session via its normal Quit path. Only show setup once the old process has
/// exited, so even a global push-to-talk shortcut cannot wake a model during a demonstration.
@MainActor
final class WorkflowWindow: NSObject, NSWindowDelegate, ObservableObject {
    private static let shared = WorkflowWindow()
    private var quit: (() -> Void)?
    private var panel: NSPanel?
    private var capture: WorkflowCapture?
    private var speech: SFSpeechProvider?
    @Published var request = ""
    @Published var selected = Set<pid_t>()
    @Published var apps: [NSRunningApplication] = []
    @Published var files: [URL] = []
    @Published var steps: [WorkflowStep] = []
    @Published var recording = false
    @Published var reviewing = false
    @Published var listening = false
    @Published var busy = false
    @Published var error = ""

    static func menuItem(quit: @escaping () -> Void) -> NSMenuItem {
        shared.quit = quit
        let item = NSMenuItem(title: "Record a workflow…", action: #selector(launchRecorder), keyEquivalent: "")
        item.target = shared
        return item
    }

    /// Opens a new copy of the app through macOS, as `PermissionGate.reopen()` does, so it keeps its permissions.
    /// Returns once the copy runs.
    private func openCopy(_ arguments: [String]) async throws {
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.arguments = arguments
        _ = try await NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config)
    }

    @objc private func launchRecorder() {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                try await openCopy(["record-workflow", String(getpid())] + CommandLine.arguments.dropFirst())
                quit?()
            } catch { NSApp.presentError(error) }
        }
    }

    static func open() async throws {
        let arguments = CommandLine.arguments
        if arguments.count > 2, let old = pid_t(arguments[2]), old > 0 {
            while kill(old, 0) == 0 { try await Task.sleep(for: .milliseconds(100)) }
        }
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 440, height: 460),
                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
        shared.panel = window
        window.title = "Record a workflow"
        window.delegate = shared
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.contentView = NSHostingView(rootView: WorkflowView(model: shared))
        shared.refresh()
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func refresh() {
        error = ""
        apps = WorkflowCapture.openApps()
            .sorted { ($0.localizedName ?? "") < ($1.localizedName ?? "") }
        selected.formIntersection(apps.map(\.processIdentifier))
        do { files = try Recordings.list() } catch { self.error = error.localizedDescription }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if recording { stop(); return false }
        guard !reviewing, !busy, !listening else { return false }
        guard CommandLine.arguments.count >= 3 else { NSApp.terminate(nil); return true }
        busy = true
        Task {
            do {
                try await openCopy(Array(CommandLine.arguments.dropFirst(3)))
                NSApp.terminate(nil)
            } catch { self.error = error.localizedDescription; busy = false }
        }
        return false
    }

    func dictate() async {
        busy = true
        defer { busy = false }
        if let speech {
            self.speech = nil
            await speech.stop()
            listening = false
            return
        }
        do {
            let provider = try SFSpeechProvider(audio: AudioInput())
            speech = provider
            try await provider.start()
            listening = true
            Task {
                for await event in provider.events {
                    guard speech === provider else { break }
                    switch event {
                    case .transcript(let t): request = t.text
                    case .error: error = "Dictation stopped. You can type the request."; await dictate(); return
                    default: break
                    }
                }
            }
        } catch {
            await speech?.stop()
            speech = nil
            self.error = "On-device dictation is unavailable. Type the request instead."
        }
    }

    func start() {
        let watcher = WorkflowCapture(request: request, selected: apps.filter { selected.contains($0.processIdentifier) }) { [weak self] in self?.steps = $0 }
        guard watcher.start() else { error = "Allow Accessibility in System Settings and try again."; return }
        capture = watcher
        recording = true
        panel?.level = .floating
        panel?.setContentSize(NSSize(width: 340, height: 64))
    }

    func stop() {
        capture?.stop()
        capture = nil
        recording = false
        reviewing = true
        panel?.level = .normal
        panel?.setContentSize(NSSize(width: 440, height: 460))
        panel?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func finish(save: Bool) {
        if save {
            do { try Recordings.save(steps) } catch { self.error = error.localizedDescription; return }
        }
        steps = []
        request = ""
        reviewing = false
        refresh()
    }

    func delete(_ url: URL) {
        do { try FileManager.default.removeItem(at: url); refresh() }
        catch { self.error = error.localizedDescription }
    }
}

private struct WorkflowView: View {
    @ObservedObject var model: WorkflowWindow
    @State private var deleting: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if model.recording {
                HStack {
                    Label("Recording", systemImage: "record.circle.fill").foregroundStyle(.red).bold()
                    Text("\(model.steps.count) steps").monospacedDigit()
                    Spacer()
                    Button("Stop") { model.stop() }.buttonStyle(.borderedProminent).tint(.red)
                }
            } else {
                if model.reviewing { review } else { setup }
                if !model.error.isEmpty { Text(model.error).foregroundStyle(.red) }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var setup: some View {
        Text("What would you like to do?").font(.headline)
        HStack {
            TextField("Enter your request", text: $model.request, axis: .vertical).lineLimit(1...3)
            Button(model.listening ? "Finish" : "Dictate", systemImage: "mic") { Task { await model.dictate() } }
                .disabled(model.busy)
        }
        HStack {
            Text("Allow these apps").bold()
            Spacer()
            Button("Refresh") { model.refresh() }
        }
        List(model.apps, id: \.processIdentifier) { app in
            let id = app.processIdentifier
            Toggle(app.localizedName ?? "App", isOn: Binding(get: { model.selected.contains(id) }, set: {
                if $0 { model.selected.insert(id) } else { model.selected.remove(id) }
            }))
        }
        Text("Saves the text these apps show, not only what you click. It stays on this Mac. In Safari and Chrome, private windows and mail or chat sites are left out. Close this window to restart SpaceWalk.").font(.caption).foregroundStyle(.secondary)
        HStack {
            Menu("Saved recordings (\(model.files.count))") {
                ForEach(model.files, id: \.self) { file in
                    Menu(String(file.lastPathComponent.prefix(20))) {
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                        Button("Delete", role: .destructive) { deleting = file }
                    }
                }
            }.disabled(model.files.isEmpty)
            Spacer()
            Button("Start") { model.start() }.buttonStyle(.borderedProminent)
                .disabled(model.busy || model.listening || model.selected.isEmpty || model.request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }.confirmationDialog("Delete this recording?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { file in
            Button("Delete", role: .destructive) { model.delete(file) }
        }
    }

    @ViewBuilder private var review: some View {
        Text(model.request).font(.headline).lineLimit(2)
        if model.steps.isEmpty { Text("No steps captured. Check the selected apps and permissions.") }
        List(model.steps.indices, id: \.self) { index in
            let step = model.steps[index]
            HStack {
                VStack(alignment: .leading) {
                    Text("\(index + 1). \(step.input.observation.app.name) · \(step.kind)").bold()
                    Text(step.control + (step.text.map { " · " + $0 } ?? "")).lineLimit(2)
                    if step.candidateID == nil { Text("Missing option").foregroundStyle(.orange) }
                }
                Spacer()
                Button("Delete step") { model.steps.remove(at: index) }
            }
        }
        HStack {
            Button("Discard", role: .destructive) { model.finish(save: false) }
            Spacer()
            Button("Save") { model.finish(save: true) }.disabled(model.steps.isEmpty).buttonStyle(.borderedProminent)
        }
    }
}
