import AppKit
import JevCore

extension MacPerception: PlayerResolving {
    public func backgroundPlayer() async -> Player {
        let outputs = MicrophoneUse.outputBundles()
        if outputs.contains(where: { $0 == Config.spotifyID || $0.hasPrefix(Config.spotifyID + ".") }) { return .spotify }
        if outputs.contains("com.apple.Music") { return .music }
        // Browser sound alone is insufficient. Require an audible tab in a non-private window.
        for id in ["com.google.Chrome", "com.apple.Safari"] where outputs.contains(where: { $0.hasPrefix(id) || $0.hasPrefix("com.apple.WebKit") && id == "com.apple.Safari" }) {
            guard let pid = Apps.running(bundleId: id)?.processIdentifier,
                  let window = AX.focusedWindow(AX.app(pid)),
                  !isPrivate(AppIdentity(name: id, bundleId: id, pid: pid), window: window, title: AX.string(window, kAXTitleAttribute)),
                  let strip = AX.tabStrip(pid: pid) else { continue }
            var player: Player?
            _ = AX.find(in: strip, maxNodes: 120, maxDepth: 4, skipInto: ["AXWebArea"]) { tab, role in
                guard role == kAXRadioButtonRole else { return false }
                let label = [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute]
                    .compactMap { AX.string(tab, $0) }.joined(separator: " ").lowercased()
                guard label.contains("playing audio") || label.contains("playing sound") else { return false }
                if label.contains("youtube") { player = .youtube }
                else if label.contains("spotify") { player = .spotifyWeb }
                else if label.contains("apple music") { player = .musicWeb }
                return player != nil
            }
            if let player { return player }
        }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: Config.spotifyID) == nil ? .youtube : .spotify
    }
}
