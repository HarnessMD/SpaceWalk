import Foundation

/// One on-screen window, as the window server describes it.
public struct WindowInfo: Codable, Sendable, Equatable {
    public var id: UInt32
    public var bundleId: String?
    public var title: String?
    public var pid: Int32?
    public var frame: Frame?
    /// Found to be a private browser window, or not shown to be an ordinary one.
    public var isPrivate = false
    public init(id: UInt32, bundleId: String?, title: String?, pid: Int32? = nil, frame: Frame? = nil) {
        self.id = id; self.bundleId = bundleId; self.title = title; self.pid = pid; self.frame = frame
    }
}

extension Frame {
    /// The same window as two sources measure it.
    public func matches(_ other: Frame?) -> Bool {
        guard let other else { return false }
        return abs(x - other.x) <= 2 && abs(y - other.y) <= 2 && abs(width - other.width) <= 2 && abs(height - other.height) <= 2
    }
}

/// A window as its own app describes it through accessibility.
public struct ReportedWindow: Sendable, Equatable {
    public var title: String
    public var frame: Frame
    public init(title: String, frame: Frame) { self.title = title; self.frame = frame }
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
        Set(windows.filter { $0.isPrivate || covers(bundleId: $0.bundleId, title: $0.title) }.map(\.id))
    }

    /// Whether a browser window is private, or cannot be shown to be an ordinary one.
    ///
    /// `titleTerms` are English. In any other language only Safari can be judged: it adds words to the
    /// title accessibility reports for a private window, and reports an ordinary one as the window list
    /// has it. Everything else counts as private there.
    /// - Parameters:
    ///   - title: from accessibility, which names private windows. The window list does not: for Safari it
    ///     has only "Start Page", and accessibility "Start Page, Private Browsing" (macOS 26).
    ///   - listed: titles the window list has at the same place. Empty without Screen Recording.
    public func isPrivate(title: String?, listed: [String], browser: String, english: Bool) -> Bool {
        guard !titleTerms.isEmpty else { return false }
        if covers(bundleId: nil, title: title) { return true }
        if browser.hasPrefix("com.apple.Safari"), let title, !title.isEmpty {
            if listed.contains(title) { return false }
            if listed.contains(where: { !$0.isEmpty && title.hasPrefix($0) }) { return true }
        }
        return !english
    }

    /// Whether a browser speaks English, from the titles in its menu bar. No answer, or half a menu bar
    /// while it starts, is not English. There is no list of other languages: whatever is not English is
    /// treated the same way.
    public static func isEnglishMenu(_ titles: [String]) -> Bool { Set(["File", "Edit", "View"]).isSubset(of: titles) }

    /// Whether nothing may be read from the window an app has in front.
    public func covers(app: AppIdentity, title: String?, listed: [String], english: Bool) -> Bool {
        covers(bundleId: app.bundleId, title: title)
            || Config.browserBundleIds.contains(app.bundleId) && isPrivate(title: title, listed: listed, browser: app.bundleId, english: english)
    }

    /// Marks a browser's private windows in the window list. One that accessibility does not report
    /// counts as private too, unless it is small and the browser has no private window.
    /// - Parameter reported: the browser's windows from accessibility; nil when it did not answer.
    public func markPrivate(_ windows: [WindowInfo], pid: Int32, browser: String, reported: [ReportedWindow]?, english: Bool) -> [WindowInfo] {
        guard !titleTerms.isEmpty else { return windows }
        let reported = reported ?? [], own = windows.filter { $0.pid == pid }
        let hidden = reported.filter { r in
            isPrivate(title: r.title, listed: own.filter { r.frame.matches($0.frame) }.compactMap(\.title), browser: browser, english: english)
        }
        return windows.map { w in
            guard w.pid == pid else { return w }
            var w = w
            if reported.contains(where: { $0.frame.matches(w.frame) }) { w.isPrivate = hidden.contains { $0.frame.matches(w.frame) } }
            else {
                // A menu or a suggestion list, which shows what its window does; or a window too new to be reported.
                let large = w.frame.map { $0.width >= 300 && $0.height >= 300 } ?? true
                w.isPrivate = reported.isEmpty || !hidden.isEmpty || large
            }
            return w
        }
    }

    /// Whether the filter leaves out a window that has turned out to be an ordinary one.
    public func leavesOutTooMuch(windows: [WindowInfo], excluded: Set<UInt32>) -> Bool {
        !excluded.intersection(windows.map(\.id)).isSubset(of: hidden(in: windows))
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
