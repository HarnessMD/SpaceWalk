import AppKit
import ApplicationServices
import Foundation
import JevCore

/// Merges the accessibility walk with recognised text, for a live or a recorded window.
public enum ScreenMerger {
    /// Below this many controls and texts, accessibility tells little about the window, so the slower,
    /// better recognition is worth its time.
    static let sparse = 10

    /// The text on the window's part of the frame.
    public static func recognise<Ref>(_ image: CGImage, display: Frame, walk: AXWalker.Walk<Ref>, accurate: Bool? = nil) -> [TextLine]? {
        try? TextReader.read(image, display: display, region: walk.windowFrame ?? display, accurate: accurate ?? (walk.elements.count + walk.texts.count < sparse))
    }

    public static func merge<Ref>(_ walk: AXWalker.Walk<Ref>, lines: [TextLine], display: Frame) -> ElementMerge.Merged {
        // Without the whole window there may be a field nobody knows of, so recognised text is not used.
        var merged = ElementMerge.merge(walk.elements, shields: walk.shields, texts: walk.texts, lines: walk.cutShort ? [] : lines, window: walk.windowFrame ?? display)
        merged.withheld = walk.withheld + merged.withheld
        for i in merged.withheld.indices { merged.withheld[i].id = String(format: "w%02d", i + 1) }
        return merged
    }
}

/// The pixels of one frame, to tell whether a part of the screen still looks the same.
struct FramePixels {
    private let data: Data, width: Int, height: Int, row: Int, display: Frame

    init?(_ frame: ScreenFrame) {
        guard let data = frame.image.dataProvider?.data as Data?, frame.image.bitsPerPixel == 32, frame.display.width > 0, frame.display.height > 0,
              data.count >= frame.image.bytesPerRow * frame.image.height else { return nil }
        self.data = data
        width = frame.image.width; height = frame.image.height; row = frame.image.bytesPerRow; display = frame.display
    }

    /// A hash of what `area` shows, apart from `except`. Good within one run of the app only.
    func hash(_ area: Frame, except: [Frame] = []) -> Int {
        func pixels(_ f: Frame) -> (x: Range<Int>, y: Range<Int>) {
            let sx = Double(width) / display.width, sy = Double(height) / display.height
            func clip(_ v: Double, _ top: Int) -> Int { max(0, min(top, Int(v))) }
            let x0 = clip(((f.x - display.x) * sx).rounded(.down), width), x1 = clip(((f.x + f.width - display.x) * sx).rounded(.up), width)
            let y0 = clip(((f.y - display.y) * sy).rounded(.down), height), y1 = clip(((f.y + f.height - display.y) * sy).rounded(.up), height)
            return (x0..<max(x0, x1), y0..<max(y0, y1))
        }
        let (xs, ys) = pixels(area), holes = except.map(pixels)
        var hasher = Hasher()
        data.withUnsafeBytes { bytes in
            for y in ys {
                var x = xs.lowerBound
                for hole in holes.filter({ $0.y.contains(y) && $0.x.overlaps(xs) }).sorted(by: { $0.x.lowerBound < $1.x.lowerBound }) {
                    if hole.x.lowerBound > x { hasher.combine(bytes: UnsafeRawBufferPointer(rebasing: bytes[(y * row + x * 4)..<(y * row + hole.x.lowerBound * 4)])) }
                    x = max(x, hole.x.upperBound)
                }
                if x < xs.upperBound { hasher.combine(bytes: UnsafeRawBufferPointer(rebasing: bytes[(y * row + x * 4)..<(y * row + xs.upperBound * 4)])) }
            }
        }
        return hasher.finalize()
    }
}

/// Screen capture and text recognition for `MacPerception`, which owns it and calls it from its own
/// actor. Read-only.
///
/// With `background` set, a look never waits for recognition. It uses the lines that were read before and whose
/// pixels are still the same, and says where accessibility leaves a gap; `MacPerception` then has the next frame
/// read off its actor.
public struct ScreenReader: Sendable {
    public let capture: ScreenCapture
    public let blackout: Blackout
    let background: Bool
    /// Accurate recognition once took more memory than the budget (seen on a virtual Mac). Then only the fast one is used.
    private var fastOnly = false
    private var tracker = ElementTracker()
    /// The last recognition. The screen is read again only when a new frame arrives or the window moves.
    private var lastText: (takenAt: TimeInterval, window: Frame?, lines: [TextLine])?

    /// Where accessibility told too little, in the last look.
    struct Gap: Sendable, Equatable { var window: String; var pid: pid_t; var frame: Frame; var shields: [Frame] }
    /// Lines read in the background, each with a hash of its own pixels.
    struct Reading: Sendable { var gap: Gap; var takenAt: TimeInterval; var screen: Int; var lines: [(line: TextLine, pixels: Int)]; var ms: Double; var tooBig = false }
    private(set) var gap: Gap?
    private(set) var reading: Reading?
    /// Pictures from before this are too old to read.
    private var notBefore = 0.0

    public init(blackout: Blackout = Blackout(), framesPerSecond: Double = 1, background: Bool = false) {
        self.blackout = blackout
        self.background = background
        capture = ScreenCapture(blackout: blackout, framesPerSecond: framesPerSecond)
    }

    /// Nothing may be read from what is in front now, or nothing is wanted any more.
    mutating func reset() {
        forget()
        tracker = ElementTracker()
        lastText = nil
        notBefore = Mono.now()
    }

    mutating func forget() { gap = nil; reading = nil }

    /// What was read may be out of date: only a picture from now on counts.
    mutating func startOver() { reading = nil; notBefore = Mono.now() }

    /// A frame the last look's gap has not been read from yet.
    func next() -> (frame: ScreenFrame, gap: Gap, last: Reading?)? {
        // A frame's time is when it arrived, a little after it was taken.
        guard let gap, let frame = capture.ring.latest, frame.takenAt > notBefore + 0.2 else { return nil }
        // Never one from before the last reading: `finish` would refuse it, and it would be read again and again.
        if let reading, frame.takenAt < reading.takenAt || frame.takenAt == reading.takenAt && reading.gap == gap { return nil }
        return (frame, gap, reading)
    }

    /// The fast mode finds a third of the text the accurate one finds (measured on 28 recorded screens).
    var accurate: Bool { !fastOnly }

    /// Off the actor: recognition takes 100 to 400 ms. nil when the window is not on the captured screen.
    static func read(_ frame: ScreenFrame, _ gap: Gap, accurate: Bool, last: Reading?) -> Reading? {
        // The process's own total says little here, since the local model lives in it too.
        let t0 = Mono.now(), memory = (now: MemoryBudget.footprint(), peak: MemoryBudget.peak())
        guard let pixels = FramePixels(frame), let covers = covers(gap) else { return nil }
        let screen = pixels.hash(gap.frame, except: gap.shields)
        // Only a field changed, as with a blinking cursor: what was read still holds.
        if var last, last.gap == gap, last.screen == screen { last.takenAt = frame.takenAt; return last }
        guard let lines = try? TextReader.read(frame.image, display: frame.display, region: gap.frame, accurate: accurate) else { return nil }
        let clear = lines.filter { l in !covers.contains { AXWalker.overlaps($0, l.frame) } }
        return Reading(gap: gap, takenAt: frame.takenAt, screen: screen, lines: clear.map { ($0, pixels.hash($0.frame)) }, ms: (Mono.now() - t0) * 1000,
                       tooBig: MemoryBudget.peak() > max(memory.peak, memory.now + MemoryBudget.processBytes))
    }

    /// The windows that lie over the one being read, whose text is not its own. nil when it is not found.
    private static func covers(_ gap: Gap) -> [Frame]? {
        let windows = ScreenCapture.windowsOnScreen()   // front to back
        guard let i = windows.firstIndex(where: { $0.pid == gap.pid && gap.frame.matches($0.frame) }) else { return nil }
        // SpaceWalk's own are not in the frame. The Dock keeps a clear window over the whole screen.
        return windows[..<i].filter { $0.pid != ProcessInfo.processInfo.processIdentifier && $0.bundleId != "com.apple.dock" }.compactMap(\.frame)
    }

    /// Only for the gap it was asked for: the window may have changed or been blacked out meanwhile.
    /// - Returns: whether there is text the last look did not have.
    mutating func finish(_ r: Reading) -> Bool {
        if r.tooBig { fastOnly = true }
        guard let gap, gap.window == r.gap.window, gap.frame == r.gap.frame, r.takenAt >= max(notBefore, reading?.takenAt ?? 0) else { return false }
        let before = reading?.lines.map(\.line) ?? []
        reading = r
        return !r.lines.isEmpty && r.lines.map(\.line) != before
    }

    /// The lines that still stand on the screen as they were read.
    private func standing(_ window: String, _ frame: Frame?) -> [TextLine] {
        guard let reading, reading.gap.window == window, reading.gap.frame == frame, let now = capture.ring.latest else { return [] }
        if now.takenAt <= reading.takenAt { return reading.lines.map(\.line) }
        guard let pixels = FramePixels(now) else { return [] }
        return reading.lines.filter { pixels.hash($0.line.frame) == $0.pixels }.map(\.line)
    }

    /// `merge` without any recognition in it.
    private mutating func mergeRead(_ walk: AXWalker.Result, window: String, pid: pid_t, inFront: Bool) -> (walk: AXWalker.Result, lines: [TextLine], display: Frame) {
        let display = AXWalker.displayFrame()
        var walk = walk
        let sparse = walk.elements.count + walk.texts.count < ScreenMerger.sparse
        let gaps = sparse || !walk.unnamed.isEmpty || walk.elements.contains { $0.text.isEmpty && !$0.editable }
        // Cut short, there may be a field nobody knows of: `ScreenMerger` then uses no recognised text.
        gap = inFront && gaps && !walk.cutShort ? walk.windowFrame.map { Gap(window: window, pid: pid, frame: $0, shields: walk.shields) } : nil
        walk.elements += walk.unnamed
        return (walk, gap == nil ? [] : standing(window, walk.windowFrame), display)
    }

    /// The walk's elements merged with the text on screen, under ids that last from one snapshot to the
    /// next, and the live references under those same ids. Recognised text has no reference.
    ///
    /// - Parameter inFront: whether the window's app is in front. If not, the picture may show another
    ///   app's window in its place, so the list comes from accessibility alone.
    mutating func merge(_ walk: AXWalker.Result, window: String, pid: pid_t, inFront: Bool) -> (elements: [Element], withheld: [Element], refs: [String: AXUIElement], ocrMs: Double?) {
        if background {
            let read = mergeRead(walk, window: window, pid: pid, inFront: inFront)
            return join(read.walk, lines: read.lines, display: read.display, window: window, ocrMs: read.lines.isEmpty ? nil : reading?.ms)
        }
        // Over budget: let the frames go and work from accessibility alone.
        let over = MemoryBudget.footprint() > MemoryBudget.processBytes
        if over { capture.ring.removeAll() }
        let frame = over || !inFront ? nil : capture.ring.latest
        let display = frame?.display ?? AXWalker.displayFrame()
        let t0 = Mono.now()
        var lines: [TextLine]?
        if let frame {
            if let last = lastText, last.takenAt == frame.takenAt, last.window == walk.windowFrame { lines = last.lines }
            else {
                // Accurate recognition can take more memory than the budget (seen on a virtual Mac). Once
                // that has happened, only the fast mode is used.
                lines = ScreenMerger.recognise(frame.image, display: display, walk: walk, accurate: MemoryBudget.peak() > MemoryBudget.processBytes ? false : nil)
            }
        }
        lastText = frame.flatMap { f in lines.map { (f.takenAt, walk.windowFrame, $0) } }
        return join(walk, lines: lines ?? [], display: display, window: window, ocrMs: lines == nil ? nil : (Mono.now() - t0) * 1000)
    }

    private mutating func join(_ walk: AXWalker.Result, lines: [TextLine], display: Frame, window: String, ocrMs: Double?) -> (elements: [Element], withheld: [Element], refs: [String: AXUIElement], ocrMs: Double?) {
        var merged = ScreenMerger.merge(walk, lines: lines, display: display)
        merged.elements = ElementMerge.withoutLookalikes(merged.elements)
        let elements = tracker.assignIds(merged.elements, window: window)
        var refs = walk.refs.filter { $0.key.hasPrefix("o") }      // off-screen controls keep the walk's ids
        for (before, after) in zip(merged.elements, elements) { if let ref = walk.refs[before.id] { refs[after.id] = ref } }
        return (elements, merged.withheld, refs, ocrMs)
    }
}
