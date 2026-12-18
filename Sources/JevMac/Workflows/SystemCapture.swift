import AppKit
import JevCore

extension SystemTask {
    func capture(_ flow: SystemWorkflow) async throws {
        let toolbar = "com.apple.screencaptureui"
        func panel() -> AXUIElement? {
            guard let pid = Apps.running(bundleId: toolbar)?.processIdentifier else { return nil }
            return windows(pid).first { window in
                AX.find(in: window) { el, _ in label(el) == "Options" || label(el) == "Record Entire Screen" } != nil
            }
        }
        func recording() -> Bool {
            for id in [toolbar, "com.apple.controlcenter", "com.apple.systemuiserver"] {
                guard let app = Apps.running(bundleId: id), let bar = AX.element(AX.app(app.processIdentifier), "AXExtrasMenuBar") else { continue }
                if AX.children(bar).contains(where: { label($0).lowercased().contains("stop recording") || label($0).lowercased().contains("stop screen recording") }) { return true }
            }
            return false
        }
        let failure = SystemFailure("screenshot", "I couldn’t verify the screenshot.")
        switch flow {
        case .copyScreen:
            let board = NSPasteboard.general, count = board.changeCount
            try key(.character("3"), [.control, .shift, .command], binding: 29)
            try await wait("screenshot_copy", failure.detail, seconds: 3) {
                board.changeCount != count && board.availableType(from: [.png, .tiff]) != nil
            }
        case .screen, .captureWindow:
            let settings = UserDefaults.standard.persistentDomain(forName: "com.apple.screencapture")
            let path = settings?["location"] as? String ?? "~/Desktop"
            let directory = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            if case .captureWindow(let title) = flow {
                guard CGPreflightScreenCaptureAccess(),
                      let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { throw failure }
                let matches = list.filter {
                    ($0[kCGWindowName as String] as? String)?.localizedCaseInsensitiveCompare(title) == .orderedSame &&
                        $0[kCGWindowLayer as String] as? Int == 0
                }
                guard matches.count == 1, let window = matches.first, let id = window[kCGWindowNumber as String] as? Int,
                      let pid = window[kCGWindowOwnerPID as String] as? pid_t, let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
                      !Blackout().covers(bundleId: bundle, title: title) else { throw SystemFailure("capture_target", "I couldn’t identify one available window.") }
                // A window ID avoids moving the pointer or capturing a different window after focus changes.
                let file = directory.appendingPathComponent("Screenshot \(UUID().uuidString).png")
                _ = try await run("/usr/sbin/screencapture", ["-x", "-l\(id)", file.path])
                guard NSImage(contentsOf: file)?.isValid == true else { throw failure }
            } else {
                let board = NSPasteboard.general, count = board.changeCount
                let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
                try key(.character("3"), [.command, .shift], binding: 28)
                try await wait("screen_image", failure.detail, seconds: 8) {
                    if board.changeCount != count && board.availableType(from: [.png, .tiff]) != nil { return true }
                    guard let names, let after = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return false }
                    return Set(after).subtracting(names).contains { name in
                        let file = directory.appendingPathComponent(name)
                        return ["png", "jpg", "jpeg", "heic", "tiff"].contains(file.pathExtension.lowercased()) && NSImage(contentsOf: file)?.isValid == true
                    }
                }
            }
        case .area:
            try key(.character("4"), [.shift, .command], binding: 30)
            try await wait("selection", "The capture selection didn’t appear.") {
                guard let pid = Apps.running(bundleId: toolbar)?.processIdentifier else { return false }
                return !windows(pid).isEmpty && panel() == nil
            }
        case .options, .record:
            if flow == .record {
                guard await MainActor.run(body: { NSScreen.screens.count == 1 }), !recording() else {
                    throw SystemFailure("display", "Recording requires one display and no active recording.")
                }
            }
            if panel() == nil { try key(.character("5"), [.command, .shift], binding: 184) }
            try await wait("toolbar", "Screenshot controls didn’t appear.") { panel() != nil }
            guard flow == .record, let window = panel() else { return }
            try press(AX.find(in: window) { el, _ in label(el) == "Record Entire Screen" })
            try await wait("record_button", "The Record button didn’t appear.") {
                AX.find(in: window) { el, role in role == kAXButtonRole && label(el) == "Record" } != nil
            }
            try press(AX.find(in: window) { el, role in role == kAXButtonRole && label(el) == "Record" })
            try await wait("recording", "I couldn’t verify recording started.", seconds: 4, until: recording)
        case .stop:
            guard recording() else { throw SystemFailure("inactive", "No screen recording was found.") }
            try key(.named(.escape), [.control, .command])
            try await wait("stop", "I couldn’t verify recording ended.") { !recording() }
        default: throw failure
        }
    }
}
