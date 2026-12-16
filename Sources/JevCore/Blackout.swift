import Foundation

/// One on-screen window, as the window server describes it.
public struct WindowInfo: Codable, Sendable, Equatable {
    public var id: UInt32
    public var bundleId: String?
    public var title: String?
    public init(id: UInt32, bundleId: String?, title: String?) { self.id = id; self.bundleId = bundleId; self.title = title }
}

/// Apps and windows that are never captured, read, or kept.
///
/// The capture filter names the windows it leaves out, so a window that opens later is not covered
/// until the filter is updated. `check` runs on every frame against the windows on screen now, and
/// a frame that could show an uncovered blackout window is thrown away. When in doubt, no frame.
public struct Blackout: Codable, Sendable, Equatable {
    public var apps: Set<String>
    /// Matched anywhere in the window title, ignoring case.
    public var titleTerms: [String]

    public init(apps: Set<String> = Blackout.defaultApps, titleTerms: [String] = Blackout.defaultTitleTerms) {
        self.apps = apps; self.titleTerms = titleTerms
    }

    public static let defaultApps: Set<String> = [
        "com.apple.Passwords", "com.apple.keychainaccess", "com.1password.1password", "com.agilebits.onepassword7",
        "com.bitwarden.desktop", "com.dashlane.dashlanephonefinal", "com.lastpass.LastPass", "org.keepassxc.keepassxc",
        Config.lockScreenBundleId,
    ]
    public static let defaultTitleTerms = ["private browsing", "incognito", "inprivate"]

    public func covers(bundleId: String?, title: String?) -> Bool {
        if let bundleId, apps.contains(bundleId) { return true }
        guard let title = title?.lowercased(), !title.isEmpty else { return false }
        return titleTerms.contains { title.contains($0.lowercased()) }
    }

    public func hidden(in windows: [WindowInfo]) -> Set<UInt32> {
        Set(windows.filter { covers(bundleId: $0.bundleId, title: $0.title) }.map(\.id))
    }

    public enum Verdict: Equatable, Sendable {
        case keep
        /// The frame may show a blackout window. Drop it, and leave these windows out from now on.
        case drop(exclude: Set<UInt32>)
    }

    public func check(windows: [WindowInfo], excluded: Set<UInt32>) -> Verdict {
        let hidden = hidden(in: windows)
        return hidden.isSubset(of: excluded) ? .keep : .drop(exclude: hidden)
    }
}
