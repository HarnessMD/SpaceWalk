import AppKit
import CoreMedia
import CoreVideo
import Foundation
import JevCore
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
    private let blackout: Blackout
    private let framesPerSecond: Double
    private let queue = DispatchQueue(label: "spacewalk.capture")
    // All below: `queue` only, except while `start` runs before the stream exists.
    private var stream: SCStream?
    private var display: SCDisplay?
    private var displayFrame = Frame(x: 0, y: 0, width: 0, height: 0)
    private var excluded: Set<UInt32> = []
    private var validFrom: Double = 0
    private var updating = false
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
        let hidden = blackout.hidden(in: content.windows.map { WindowInfo(id: $0.windowID, bundleId: $0.owningApplication?.bundleIdentifier, title: $0.title) })
        let config = SCStreamConfiguration()
        let size = MemoryBudget.frameSize(width: Double(display.width), height: Double(display.height))
        config.width = size.width
        config.height = size.height
        config.minimumFrameInterval = CMTime(value: 1000, timescale: CMTimeScale(framesPerSecond * 1000))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.queueDepth = 3
        config.showsCursor = false
        config.capturesAudio = false
        let filter = SCContentFilter(display: display, excludingWindows: content.windows.filter { hidden.contains($0.windowID) })
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        queue.sync {
            self.display = display
            let f = display.frame
            self.displayFrame = Frame(x: f.minX, y: f.minY, width: f.width, height: f.height)
            self.excluded = hidden
            self.stream = stream
        }
        try await stream.startCapture()
    }

    public func stop() async {
        let stream = queue.sync { () -> SCStream? in defer { self.stream = nil }; return self.stream }
        try? await stream?.stopCapture()
        ring.removeAll()
    }

    public func stream(_ stream: SCStream, didStopWithError error: any Error) {
        queue.async { self.stream = nil }
        ring.removeAll()
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid, Self.isComplete(sample), let pixels = sample.imageBuffer else { return }
        if case .drop(let exclude) = blackout.check(windows: Self.windowsOnScreen(), excluded: excluded) {
            counts.dropped += 1
            ring.removeAll()     // a window that turned private may be in the earlier frames too
            leaveOut(exclude)
            return
        }
        // A frame taken under the old filter can arrive after the new one is in place.
        guard !updating, sample.presentationTimeStamp.seconds >= validFrom else { counts.dropped += 1; return }
        autoreleasepool {
            guard let image = Self.copy(pixels) else { return }
            if ring.append(ScreenFrame(image: image, takenAt: Mono.now(), display: displayFrame)) { counts.kept += 1 }
        }
    }

    private func leaveOut(_ ids: Set<UInt32>) {
        guard !updating, let display, let stream else { return }
        updating = true
        Task {
            var applied: Set<UInt32>?
            if let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) {
                let windows = content.windows.filter { ids.contains($0.windowID) }
                let filter = SCContentFilter(display: display, excludingWindows: windows)
                if (try? await stream.updateContentFilter(filter)) != nil { applied = Set(windows.map(\.windowID)) }
            }
            queue.async { [applied] in
                // Not applied: `excluded` stays as it was, so the next frame is dropped and tries again.
                if let applied { self.excluded = applied; self.validFrom = CMClockGetTime(CMClockGetHostTimeClock()).seconds }
                self.updating = false
            }
        }
    }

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
            return WindowInfo(id: id, bundleId: bundle, title: w[kCGWindowName] as? String)
        }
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
