import AppKit
import CoreServices
import JevCore

enum LocalDocuments {
    static let images: Set<String> = ["jpg", "jpeg", "png", "heic", "gif", "tif", "tiff", "webp", "bmp"]
    static let spreadsheets: Set<String> = ["csv", "tsv", "numbers", "xls", "xlsx", "ods"]
    static let documents = images.union(spreadsheets).union(["md", "swift", "js", "ts", "json", "py", "java", "c", "cpp", "h", "css", "html"]).union(["pdf", "txt", "rtf", "pages", "numbers", "key", "docx", "xlsx", "pptx"])

    static func safe(_ file: URL, home: URL, imagesOnly: Bool, options: DocumentOptions? = nil) -> Bool {
        let allowed = imagesOnly ? images : (options?.spreadsheet == true ? spreadsheets : documents)
        let folder = options?.folder == true
        let prefix = home.path + "/"
        guard file.path.hasPrefix(prefix),
              !file.path.dropFirst(prefix.count).lowercased().hasPrefix("library/"),
              file.resolvingSymlinksInPath() == file,
              !file.lastPathComponent.hasPrefix("."),
              folder || allowed.contains(file.pathExtension.lowercased()),
              let values = try? file.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isExecutableKey, .isAliasFileKey, .isPackageKey]),
              folder ? values.isDirectory == true : (values.isRegularFile == true && values.isExecutable == false), values.isAliasFile == false,
              values.isPackage == false else { return false }
        var parent = file.deletingLastPathComponent()
        while parent.path != home.path {
            guard parent.path.hasPrefix(home.path + "/"), !parent.lastPathComponent.hasPrefix("."),
                  (try? parent.resourceValues(forKeys: [.isPackageKey]).isPackage) == false else { return false }
            parent.deleteLastPathComponent()
        }
        return true
    }

    static func normalized(_ name: String) -> String {
        name.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }

    static func rank(_ file: URL, term: String) -> Int {
        let stem = normalized(file.hasDirectoryPath ? file.lastPathComponent : file.deletingPathExtension().lastPathComponent)
        if stem == term || normalized(file.lastPathComponent) == term { return 0 }
        return stem.hasPrefix(term) ? 1 : 2
    }

    static func matches(_ term: String, imagesOnly: Bool, options: DocumentOptions? = nil) async -> [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
        // Never interpolate Spotlight syntax supplied by speech.
        let name = term.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: "*")
        guard !name.isEmpty,
              let query = MDQueryCreate(nil, "kMDItemFSName == '*\(name)*'cd" as CFString, nil, nil) else { return [] }
        MDQuerySetSearchScope(query, [home.path] as CFArray, 0)
        let deadline = Mono.now() + 2
        let limit = 200
        MDQuerySetMaxCount(query, limit)
        MDQuerySetDispatchQueue(query, DispatchQueue.global(qos: .userInitiated))
        guard MDQueryExecute(query, 0) else { return [] }
        defer { MDQueryStop(query) }
        while !MDQueryIsGatheringComplete(query) {
            guard !Task.isCancelled, Mono.now() < deadline else { return [] }
            try? await Task.sleep(for: .milliseconds(20))
        }
        let wanted = normalized(term)
        var results: [(file: URL, rank: Int, used: Date)] = []
        for i in 0..<min(limit, MDQueryGetResultCount(query)) {
            guard Mono.now() < deadline, !Task.isCancelled else { return [] }
            guard let ref = MDQueryGetResultAtIndex(query, i) else { continue }
            let item = Unmanaged<MDItem>.fromOpaque(ref).takeUnretainedValue()
            guard let path = MDItemCopyAttribute(item, kMDItemPath) as? String else { continue }
            let file = URL(fileURLWithPath: path)
            if safe(file, home: home, imagesOnly: imagesOnly, options: options) {
                let date = MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date ?? .distantPast
                results.append((file, rank(file, term: wanted), date))
            }
        }
        results.sort {
            if $0.rank != $1.rank { return $0.rank < $1.rank }
            if $0.used != $1.used { return $0.used > $1.used }
            return $0.file.path < $1.file.path
        }
        guard let best = results.first else { return [] }
        return results.prefix { $0.rank == best.rank && (options?.reveal == true || $0.used == best.used) }.map(\.file)
    }
}
