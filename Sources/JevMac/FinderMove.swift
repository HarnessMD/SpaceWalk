import AppKit

/// Follow a single selected item through a same-volume Finder rename or move.
final class FinderMove {
    let original: String
    private let descriptor: Int32
    private var destination: String?

    static func selected(in window: AXUIElement) -> FinderMove? {
        var paths = Set<String>()
        _ = AX.find(in: window, maxNodes: 300) { item, _ in
            if AX.bool(item, kAXSelectedAttribute) == true,
               let raw = AX.attr(item, kAXURLAttribute),
               let url = (raw as? URL) ?? (raw as? String).flatMap({ URL(string: $0) }),
               url.isFileURL { paths.insert(url.path) }
            return paths.count > 1
        }
        guard paths.count == 1, let path = paths.first else { return nil }
        return FinderMove(path)
    }

    init?(_ path: String) {
        let fd = open(path, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        // Use the same filesystem spelling for both ends (e.g. /var and /private/var).
        guard let canonical = Self.path(of: fd) else { close(fd); return nil }
        descriptor = fd
        original = canonical
    }

    deinit { close(descriptor) }

    private static func path(of descriptor: Int32) -> String? {
        var bytes = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(descriptor, F_GETPATH, &bytes) == 0 else { return nil }
        return FileManager.default.string(withFileSystemRepresentation: bytes, length: strlen(bytes))
    }

    func record() -> Bool {
        guard let path = Self.path(of: descriptor), path != original else { return false }
        destination = path
        return true
    }

    func restore(redo: Bool) -> Bool {
        guard let destination else { return false }
        let source = redo ? original : destination
        let target = redo ? destination : original
        var saved = stat(), current = stat()
        guard Self.path(of: descriptor) == source, fstat(descriptor, &saved) == 0, lstat(source, &current) == 0,
              saved.st_ino == current.st_ino, saved.st_dev == current.st_dev else { return false }
        return renamex_np(source, target, UInt32(RENAME_EXCL)) == 0
    }
}
