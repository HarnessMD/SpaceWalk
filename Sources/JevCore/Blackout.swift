import Foundation

/// One on-screen window, as the window server describes it.
public struct WindowInfo: Codable, Sendable, Equatable {
    public var id: UInt32
    public var bundleId: String?
    public var title: String?
    public var pid: Int32?
    public init(id: UInt32, bundleId: String?, title: String?, pid: Int32? = nil) { self.id = id; self.bundleId = bundleId; self.title = title; self.pid = pid }
}

/// Apps and windows that are never captured, read, or kept.
///
/// The capture filter leaves out whole apps, so whatever they open later is covered too. Windows known
/// only by their title (private browsing) are left out one by one, so a new one is not covered until
/// the filter is updated. `check` compares the windows on screen with what the filter covers, several
/// times a second and at every frame. When in doubt, no frame.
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

    /// - Parameters:
    ///   - excluded: windows the filter leaves out by name.
    ///   - excludedApps: processes the filter leaves out whole.
    public func check(windows: [WindowInfo], excluded: Set<UInt32>, excludedApps: Set<Int32> = []) -> Verdict {
        let hidden = hidden(in: windows.filter { w in !(w.pid.map(excludedApps.contains) ?? false) })
        return hidden.isSubset(of: excluded) ? .keep : .drop(exclude: hidden)
    }
}

/// Remembers when an uncovered blackout window was last on screen, so that a frame taken around then
/// is not kept even if the window has closed by the time the frame arrives.
public struct BlackoutWatch: Sendable {
    /// How often the window list is read. A window that opens and closes in less time can be missed.
    public static let interval = 0.15
    /// A frame must be this much later than the last sighting: one interval, and time to fade out.
    public static let margin = 0.4
    public private(set) var lastSeen: Double?

    public init() {}
    public mutating func saw(at time: Double) { lastSeen = max(lastSeen ?? time, time) }
    public func allows(frameAt time: Double) -> Bool { lastSeen.map { time > $0 + Self.margin } ?? true }
}
