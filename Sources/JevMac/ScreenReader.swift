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

/// Screen capture and text recognition for `MacPerception`, which owns it and calls it from its own
/// actor. Read-only.
public struct ScreenReader: Sendable {
    public let capture: ScreenCapture
    public let blackout: Blackout
    private var tracker = ElementTracker()
    /// The last recognition. The screen is read again only when a new frame arrives or the window moves.
    private var lastText: (takenAt: TimeInterval, window: Frame?, lines: [TextLine])?

    public init(blackout: Blackout = Blackout(), framesPerSecond: Double = 1) {
        self.blackout = blackout
        capture = ScreenCapture(blackout: blackout, framesPerSecond: framesPerSecond)
    }

    /// The walk's elements merged with the text on screen, under ids that last from one snapshot to the
    /// next, and the live references under those same ids. Recognised text has no reference.
    ///
    /// - Parameter inFront: whether the window's app is in front. If not, the picture may show another
    ///   app's window in its place, so the list comes from accessibility alone.
    mutating func merge(_ walk: AXWalker.Result, window: String, inFront: Bool) -> (elements: [Element], withheld: [Element], refs: [String: AXUIElement], ocrMs: Double?) {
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
        let merged = ScreenMerger.merge(walk, lines: lines ?? [], display: display)
        let elements = tracker.assignIds(merged.elements, window: window)
        var refs = walk.refs.filter { $0.key.hasPrefix("o") }      // off-screen controls keep the walk's ids
        for (before, after) in zip(merged.elements, elements) { if let ref = walk.refs[before.id] { refs[after.id] = ref } }
        return (elements, merged.withheld, refs, lines == nil ? nil : (Mono.now() - t0) * 1000)
    }
}
