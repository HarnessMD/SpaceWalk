import AppKit
import ApplicationServices
import Foundation
import ImageIO
import JevCore
import UniformTypeIdentifiers

/// A recorded screen: `<name>.tree.json` and `<name>.png`. The picture shows the window only, at
/// one pixel per point.
public struct ScreenFixture: Sendable {
    public var name: String
    public var tree: RecordedAXTree
    public var image: CGImage

    public static func loadAll(in directory: URL) throws -> [ScreenFixture] {
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        return try files.filter { $0.lastPathComponent.hasSuffix(".tree.json") }.sorted { $0.path < $1.path }.map { file in
            let name = String(file.lastPathComponent.dropLast(".tree.json".count))
            let tree = try JSONDecoder().decode(RecordedAXTree.self, from: Data(contentsOf: file))
            guard let source = CGImageSourceCreateWithURL(directory.appending(path: "\(name).png") as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw CocoaError(.fileReadCorruptFile) }
            return ScreenFixture(name: name, tree: tree, image: image)
        }
    }

    /// What the picture shows: the part of the window that was on the display.
    public var shown: Frame { tree.nodes.first?.node.frame.map { AXWalker.intersect($0, tree.display) } ?? tree.display }

    /// - Parameter accurate: nil lets the reader choose, as it does live.
    public func read(accurate: Bool? = nil) -> (elements: [Element], lines: [TextLine]?, ocrMs: Double) {
        let walk = tree.walk(), t0 = Mono.now()
        let lines = ScreenMerger.recognise(image, display: shown, walk: walk, accurate: accurate)
        let ocrMs = (Mono.now() - t0) * 1000
        return (ScreenMerger.merge(walk, lines: lines ?? [], display: shown).elements, lines, ocrMs)
    }

    /// Judged against every visible static text in the recorded tree: how many the merged list holds,
    /// and how many text recognition finds by itself (what to expect in apps that report no text).
    public struct Quality: Sendable {
        public var controls = 0, unlabelled = 0, reported = 0, fromPixels = 0
        public var texts = 0, inList = 0, recognised = 0
        public var missing: [String] = []
        public init() {}
    }

    public func quality(_ elements: [Element], lines: [TextLine]) -> Quality {
        var q = Quality()
        for e in elements {
            if e.role != "text" { q.controls += 1; if e.text.isEmpty { q.unlabelled += 1 } }
            else if e.fromPixels == true { q.fromPixels += 1 } else { q.reported += 1 }
        }
        func fold(_ s: String) -> String { String(s.lowercased().filter { $0.isLetter || $0.isNumber }.prefix(24)) }
        func whole(_ s: [String]) -> String { s.map { $0.lowercased().filter { $0.isLetter || $0.isNumber } }.joined(separator: " ") }
        let list = whole(elements.map(\.text)), seen = whole(lines.map(\.text))
        for n in tree.nodes where n.node.role == kAXStaticTextRole {
            guard let f = n.node.frame, f.width >= 4, f.height >= 4 else { continue }
            let (x, y) = f.center
            guard x >= shown.x, x <= shown.x + shown.width, y >= shown.y, y <= shown.y + shown.height else { continue }
            let text = fold(AXWalker.clean(n.node.value ?? n.node.title ?? ""))
            guard text.count >= 3 else { continue }
            q.texts += 1
            if list.contains(text) { q.inList += 1 } else { q.missing.append(n.node.value ?? n.node.title ?? "") }
            if seen.contains(text) { q.recognised += 1 }
        }
        return q
    }

    /// Saves the focused window of a running app. Needs Accessibility and Screen Recording.
    @MainActor
    public static func record(app: NSRunningApplication, name: String, to directory: URL) async throws {
        let pid = app.processIdentifier
        guard let window = AX.focusedWindow(AX.app(pid)) else { throw CocoaError(.fileNoSuchFile) }
        let display = AXWalker.displayFrame()
        let tree = RecordedAXTree.record(LiveAXTree(), root: window, app: app.localizedName ?? "", bundleId: app.bundleIdentifier ?? "", display: display)
        let capture = ScreenCapture(framesPerSecond: 2)
        try await capture.start()
        for _ in 0..<40 where capture.ring.latest == nil { try await Task.sleep(for: .milliseconds(100)) }
        let frame = capture.ring.latest
        await capture.stop()
        guard let frame, let shown = tree.nodes.first?.node.frame.map({ AXWalker.intersect($0, frame.display) }) else { throw CocoaError(.fileNoSuchFile) }
        let s = Double(frame.image.width) / frame.display.width
        let crop = CGRect(x: (shown.x - frame.display.x) * s, y: (shown.y - frame.display.y) * s, width: shown.width * s, height: shown.height * s).integral
        guard let image = frame.image.cropping(to: crop) else { throw CocoaError(.fileWriteUnknown) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(tree).write(to: directory.appending(path: "\(name).tree.json"))
        guard let out = CGImageDestinationCreateWithURL(directory.appending(path: "\(name).png") as CFURL, UTType.png.identifier as CFString, 1, nil) else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(out, image, nil)
        guard CGImageDestinationFinalize(out) else { throw CocoaError(.fileWriteUnknown) }
    }
}
