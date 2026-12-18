import Foundation
import JevCore

extension MacPerception: FinderResolving {
    public func hasFolder(_ name: String) async -> Bool { FinderPlaces.url(name) != nil }
}

extension LiveElements: FinderResolving {
    public func hasFolder(_ name: String) async -> Bool { FinderPlaces.url(name) != nil }
}

enum FinderPlaces {
    static func url(_ name: String) -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let finder = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app/Contents/Applications")
        switch name {
        case "applications", "apps": return URL(fileURLWithPath: "/Applications")
        case "utilities": return URL(fileURLWithPath: "/System/Applications/Utilities")
        case "home": return home
        case "downloads", "desktop", "documents", "pictures", "movies", "public", "library":
            return home.appendingPathComponent(name.capitalized)
        case "music folder": return home.appendingPathComponent("Music")
        case "trash", "bin": return home.appendingPathComponent(".Trash")
        case "recents", "recent files": return finder.appendingPathComponent("Recents.app")
        case "airdrop", "air drop": return finder.appendingPathComponent("AirDrop.app")
        case "icloud", "icloud drive", "i cloud drive": return finder.appendingPathComponent("iCloud Drive.app")
        case "computer", "network": return finder.appendingPathComponent(name.capitalized + ".app")
        case "shared": return URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app/Contents/Resources/MyLibraries/SharedWithMe.cannedSearch")
        default:
            let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: .skipHiddenVolumes) ?? []
            let matches = volumes.filter { normalized($0.lastPathComponent) == name }
            return matches.count == 1 ? matches[0] : nil
        }
    }

    private static func normalized(_ name: String) -> String {
        name.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }
}
