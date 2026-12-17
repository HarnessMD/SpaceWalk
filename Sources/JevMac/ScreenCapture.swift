import AppKit
import ApplicationServices
import CoreMedia
import CoreVideo
import Foundation
import JevCore
import os
import ScreenCaptureKit

/// One stored frame: our own copy of the pixels, never the stream's buffer (holding those stalls
/// the stream).
public struct ScreenFrame: RingItem, @unchecked Sendable {
    public let image: CGImage
    public let takenAt: TimeInterval
    /// The display it shows, in accessibility coordinates (points, top-left origin).
    public let display: Frame
    public var byteCount: Int { image.bytesPerRow * image.height }

    public init(image: CGImage, takenAt: TimeInterval, display: Frame) { self.image = image; self.takenAt = takenAt; self.display = display }
}

/// Low-frame-rate capture of the main display into a small ring buffer. Read-only: it never sends
/// input. Frames stay in memory and are dropped when a blackout window could be in them.
public final class ScreenCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    public enum CaptureError: Error { case noDisplay }

    public struct Counts: Sendable, Equatable { public var kept = 0, dropped = 0 }

    public let ring: FrameRing<ScreenFrame>
    /// Called on the capture queue after each frame that is kept.
    let onFrame = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    private let blackout: Blackout
    private let framesPerSecond: Double
    private let queue = DispatchQueue(label: "spacewalk.capture")
    // All below: `queue` only, except while `start` runs before the stream exists.
    private var stream: SCStream?
    private var display: SCDisplay?
    private var displayFrame = Frame(x: 0, y: 0, width: 0, height: 0)
    private var excluded: Set<UInt32> = []
    private var excludedApps: Set<Int32> = []
    private var watch = BlackoutWatch()
    private var validFrom: Double = 0
    private var updating = false, updateAgain = false
    /// Refreshes still allowed to get a first frame after a drop: a still screen sends none by itself.
    private var retries = 0
    private var cover: Cover?, config: SCStreamConfiguration?
    private var timer: DispatchSourceTimer?
    private var launches: NSObjectProtocol?
    private var counts = Counts()

    /// `framesPerSecond` is held to 1...2. The system sends a frame only when the screen changes.
    public init(blackout: Blackout = Blackout(), framesPerSecond: Double = 1,
                ring: FrameRing<ScreenFrame> = FrameRing(maxCount: MemoryBudget.ringFrames, maxBytes: MemoryBudget.ringBytes)) {
        self.blackout = blackout
        self.framesPerSecond = min(2, max(1, framesPerSecond))
        self.ring = ring
    }

    public var stats: Counts { queue.sync { counts } }

    public func start() async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else { throw CaptureError.noDisplay }
        let config = SCStreamConfiguration()
        let size = MemoryBudget.frameSize(width: Double(display.width), height: Double(display.height))
        config.width = size.width
        config.height = size.height
        config.minimumFrameInterval = CMTime(value: 1000, timescale: CMTimeScale(framesPerSecond * 1000))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.queueDepth = 3
        config.showsCursor = false
        config.capturesAudio = false
        let cover = Self.cover(content, display: display, blackout: blackout)
        let stream = SCStream(filter: cover.filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        queue.sync {
            self.display = display
            let f = display.frame
            self.displayFrame = Frame(x: f.minX, y: f.minY, width: f.width, height: f.height)
            self.cover = cover; self.config = config
            self.excluded = cover.windows
            self.excludedApps = cover.apps
            self.stream = stream
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: BlackoutWatch.interval, leeway: .milliseconds(20))
            timer.setEventHandler { [weak self] in self?.sweep() }
            timer.resume()
            self.timer = timer
            // A blackout app that starts later is left out before it shows anything, when it can be.
            // The sweep catches it otherwise.
            self.launches = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: nil) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                guard let self, self.blackout.covers(bundleId: app?.bundleIdentifier, title: nil) else { return }
                self.queue.async { self.updateFilter() }
            }
        }
        do { try await stream.startCapture() } catch { queue.sync { _ = end() }; throw error }
    }

    /// A picture taken now, under the rules the stream's frames are kept by. nil when they say no. It is not put in
    /// the ring.
    func picture() async -> ScreenFrame? {
        let before = queue.sync { () -> (cover: Cover, config: SCStreamConfiguration, from: Double)? in
            sweep()
            guard stream != nil, !updating, let cover, let config else { return nil }
            return (cover, config, validFrom)
        }
        guard let before else { return nil }
        let at = Mono.now(), host = Self.hostTime()
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: before.cover.filter, configuration: before.config) else { return nil }
        return queue.sync {
            sweep()
            guard stream != nil, !updating, validFrom == before.from, watch.allows(frameAt: host) else { return nil }
            return ScreenFrame(image: image, takenAt: at, display: displayFrame)
        }
    }

    /// False after `stop`, and once the system has ended the capture itself.
    var isRunning: Bool { queue.sync { stream != nil } }

    public func stop() async {
        let stream = queue.sync { end() }
        try? await stream?.stopCapture()
        ring.removeAll()
    }

    public func stream(_ stream: SCStream, didStopWithError error: any Error) {
        queue.async { if self.stream === stream { _ = self.end() }; self.ring.removeAll() }
    }

    /// On `queue`.
    private func end() -> SCStream? {
        timer?.cancel(); timer = nil
        if let launches { NSWorkspace.shared.notificationCenter.removeObserver(launches) }
        launches = nil
        defer { stream = nil }
        return stream
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, self.stream === stream, sample.isValid, Self.isComplete(sample), let pixels = sample.imageBuffer else { return }
        sweep()
        // A frame taken under the old filter can arrive after the new one is in place.
        let takenAt = sample.presentationTimeStamp.seconds
        guard !updating, takenAt >= validFrom, watch.allows(frameAt: takenAt) else {
            // The screen has changed and this frame cannot show how, so the earlier ones are out of date.
            counts.dropped += 1; retries = 3; ring.removeAll()
            return
        }
        autoreleasepool {
            guard let image = Self.copy(pixels) else { return }
            if ring.append(ScreenFrame(image: image, takenAt: Mono.now(), display: displayFrame)) { counts.kept += 1; retries = 0 }
        }
        onFrame.withLock { $0 }?()
    }

    /// Reads the window list. A blackout window the filter does not cover empties the ring (a window that
    /// turned private may be in the earlier frames too) and gets the filter updated. On `queue`.
    private func sweep() {
        let now = Self.hostTime()
        let windows = Self.inspect(Self.windowsOnScreen(), blackout: blackout)
        if case .drop = blackout.check(windows: windows, excluded: excluded, excludedApps: excludedApps) {
            watch.saw(at: Self.hostTime())
            ring.removeAll()
            retries = 3
            updateFilter()
        } else if !updating, blackout.leavesOutTooMuch(windows: windows, excluded: excluded) {
            updateFilter()
        } else if retries > 0, !updating, now > validFrom + 1, watch.allows(frameAt: now) {
            retries -= 1
            updateFilter()
        }
    }

    /// On `queue`. Not applied: what is covered stays as it was, so the next sweep tries again.
    private func updateFilter() {
        guard let display, let stream else { return }
        guard !updating else { updateAgain = true; return }
        updating = true
        Task {
            var applied: Cover?
            if let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) {
                let cover = Self.cover(content, display: display, blackout: blackout)
                if (try? await stream.updateContentFilter(cover.filter)) != nil { applied = cover }
            }
            queue.async { [applied] in
                if let applied { self.cover = applied; self.excluded = applied.windows; self.excludedApps = applied.apps; self.validFrom = Self.hostTime() }
                self.updating = false
                if self.updateAgain { self.updateAgain = false; self.updateFilter() }
            }
        }
    }

    private struct Cover: @unchecked Sendable { var filter: SCContentFilter; var windows: Set<UInt32>; var apps: Set<Int32> }

    private static func cover(_ content: SCShareableContent, display: SCDisplay, blackout: Blackout) -> Cover {
        // SpaceWalk's own panel, card and cursor lie over the app it works in. Nothing is read from them.
        let own = ProcessInfo.processInfo.processIdentifier
        let apps = content.applications.filter { blackout.apps.contains($0.bundleIdentifier) || $0.processID == own }
        let pids = Set(apps.map(\.processID))
        let others = content.windows.filter { w in !(w.owningApplication.map { pids.contains($0.processID) } ?? false) }
        let hidden = blackout.hidden(in: inspect(others.map { w in
            WindowInfo(id: w.windowID, bundleId: w.owningApplication?.bundleIdentifier, title: w.title, pid: w.owningApplication?.processID,
                       frame: Frame(x: w.frame.minX, y: w.frame.minY, width: w.frame.width, height: w.frame.height))
        }, blackout: blackout))
        let windows = others.filter { hidden.contains($0.windowID) }
        // For windows of other apps, "excepting" means left out as well.
        return Cover(filter: SCContentFilter(display: display, excludingApplications: apps, exceptingWindows: windows), windows: Set(windows.map(\.windowID)), apps: pids)
    }

    private static func hostTime() -> Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

    private static func isComplete(_ sample: CMSampleBuffer) -> Bool {
        let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first
        return (info?[.status] as? Int) == SCFrameStatus.complete.rawValue
    }

    public static func windowsOnScreen() -> [WindowInfo] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[CFString: Any]] ?? []
        var bundles: [pid_t: String?] = [:]
        return list.compactMap { w in
            guard let id = w[kCGWindowNumber] as? UInt32, let pid = w[kCGWindowOwnerPID] as? pid_t else { return nil }
            let bundle = bundles[pid] ?? NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
            bundles[pid] = .some(bundle)
            let bounds = (w[kCGWindowBounds] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }
            return WindowInfo(id: id, bundleId: bundle, title: w[kCGWindowName] as? String, pid: pid,
                              frame: bounds.map { Frame(x: $0.minX, y: $0.minY, width: $0.width, height: $0.height) })
        }
    }

    /// The front window at a point, apart from SpaceWalk's own and the clear one the Dock keeps over the whole screen.
    static func topWindow(at p: ScreenPoint) -> WindowInfo? {
        windowsOnScreen().first { w in
            guard w.pid != ProcessInfo.processInfo.processIdentifier, w.bundleId != "com.apple.dock", let f = w.frame else { return false }
            return p.x >= f.x && p.x <= f.x + f.width && p.y >= f.y && p.y <= f.y + f.height
        }
    }

    /// What the window list calls the windows at one place. Empty without Screen Recording.
    static func titles(pid: pid_t, at frame: Frame?) -> [String] {
        guard let frame else { return [] }
        return windowsOnScreen().filter { $0.pid == pid && frame.matches($0.frame) }.compactMap(\.title)
    }

    /// Asks each browser with a window in the list which of its windows are private.
    static func inspect(_ windows: [WindowInfo], blackout: Blackout) -> [WindowInfo] {
        var out = windows, asked: Set<Int32> = []
        for w in windows {
            guard let pid = w.pid, let bundle = w.bundleId, Browser.isBrowser(bundle), asked.insert(pid).inserted else { continue }
            out = blackout.markPrivate(out, pid: pid, browser: bundle, reported: reportedWindows(pid), english: Browser.isEnglish(bundle, pid: pid))
        }
        return out
    }

    /// nil when the browser does not answer in time, or Accessibility is not granted. One call for the
    /// list and one per window.
    private static func reportedWindows(_ pid: Int32) -> [ReportedWindow]? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var list: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &list) == .success, let windows = list as? [AXUIElement] else { return nil }
        var out: [ReportedWindow] = []
        for w in windows {
            AXUIElementSetMessagingTimeout(w, 0.25)
            var values: CFArray?
            let names = [kAXTitleAttribute, kAXPositionAttribute, kAXSizeAttribute] as CFArray
            guard AXUIElementCopyMultipleAttributeValues(w, names, AXCopyMultipleAttributeOptions(rawValue: 0), &values) == .success,
                  let v = values as? [AnyObject], v.count == 3, CFGetTypeID(v[1]) == AXValueGetTypeID(), CFGetTypeID(v[2]) == AXValueGetTypeID() else { return nil }
            var point = CGPoint.zero, size = CGSize.zero
            guard AXValueGetValue(v[1] as! AXValue, .cgPoint, &point), AXValueGetValue(v[2] as! AXValue, .cgSize, &size) else { return nil }
            out.append(ReportedWindow(title: v[0] as? String ?? "", frame: Frame(x: point.x, y: point.y, width: size.width, height: size.height)))
        }
        return out
    }

    /// Copies the pixels out, so the stream gets its buffer back at once.
    static func copy(_ pixels: CVPixelBuffer) -> CGImage? {
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixels) else { return nil }
        let width = CVPixelBufferGetWidth(pixels), height = CVPixelBufferGetHeight(pixels), row = CVPixelBufferGetBytesPerRow(pixels)
        guard let provider = CGDataProvider(data: Data(bytes: base, count: row * height) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: row, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
