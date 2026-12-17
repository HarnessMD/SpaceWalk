import AppKit
import CoreServices
import JevCore

enum LocalDocuments {
    static let images: Set<String> = ["jpg", "jpeg", "png", "heic", "gif", "tif", "tiff", "webp", "bmp"]
    static let documents = images.union(["pdf", "txt", "rtf", "pages", "numbers", "key", "docx", "xlsx", "pptx"])

    static func safe(_ file: URL, home: URL, imagesOnly: Bool) -> Bool {
        let allowed = imagesOnly ? images : documents
        let prefix = home.path + "/"
        guard file.path.hasPrefix(prefix),
              !file.path.dropFirst(prefix.count).lowercased().hasPrefix("library/"),
              file.resolvingSymlinksInPath() == file,
              allowed.contains(file.pathExtension.lowercased()),
              let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isExecutableKey, .isAliasFileKey, .isPackageKey]),
              values.isRegularFile == true, values.isExecutable == false, values.isAliasFile == false,
              values.isPackage == false else { return false }
        var parent = file.deletingLastPathComponent()
        while parent.path != home.path {
            guard parent.path.hasPrefix(home.path + "/"), !parent.lastPathComponent.hasPrefix("."),
                  (try? parent.resourceValues(forKeys: [.isPackageKey]).isPackage) == false else { return false }
            parent.deleteLastPathComponent()
        }
        return true
    }

    static func matches(_ term: String, imagesOnly: Bool) -> [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
        // Never interpolate Spotlight syntax supplied by speech.
        let name = term.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: "*")
        guard !name.isEmpty,
              let query = MDQueryCreate(nil, "kMDItemFSName == '*\(name)*'cd" as CFString, nil, nil) else { return [] }
        MDQuerySetSearchScope(query, [home.path] as CFArray, 0)
        guard MDQueryExecute(query, CFOptionFlags(kMDQuerySynchronous.rawValue)) else { return [] }
        var results = [URL]()
        for i in 0..<MDQueryGetResultCount(query) {
            guard let ref = MDQueryGetResultAtIndex(query, i) else { continue }
            let item = Unmanaged<MDItem>.fromOpaque(ref).takeUnretainedValue()
            guard let path = MDItemCopyAttribute(item, kMDItemPath) as? String else { continue }
            let file = URL(fileURLWithPath: path)
            if safe(file, home: home, imagesOnly: imagesOnly) { results.append(file) }
            if results.count == 50 { break }
        }
        return results
    }
}
