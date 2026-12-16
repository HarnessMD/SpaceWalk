import CoreGraphics
import Foundation
import Testing
@testable import JevCore
@testable import JevMac

/// Perception over recorded standard Mac screens: no live screen and no permissions.
@Suite(.serialized) struct ScreenFixtureTests {
    static let screens: [ScreenFixture] = {
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try! ScreenFixture.loadAll(in: root.appending(path: "fixtures/screens"))
    }()

    @Test func fastReadingOfEveryScreenStaysInTheMemoryBudget() throws {
        #expect(Self.screens.count >= 20)
        // A full ring of large frames, as it would be live.
        let ring = FrameRing<ScreenFrame>(maxCount: MemoryBudget.ringFrames, maxBytes: MemoryBudget.ringBytes)
        for _ in 0..<4 {
            let c = try #require(CGContext(data: nil, width: 1920, height: 1200, bitsPerComponent: 8, bytesPerRow: 7680, space: CGColorSpaceCreateDeviceRGB(),
                                           bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue))
            c.setFillColor(gray: 0.5, alpha: 1); c.fill(CGRect(x: 0, y: 0, width: 1920, height: 1200))
            ring.append(ScreenFrame(image: try #require(c.makeImage()), takenAt: 0, display: Frame(x: 0, y: 0, width: 1920, height: 1200)))
        }
        #expect(ring.byteCount > 20_000_000 && ring.byteCount <= MemoryBudget.ringBytes)
        for s in Self.screens {
            let r = s.read(accurate: false)
            #expect(r.lines != nil && !r.elements.isEmpty, "\(s.name)")
            #expect(MemoryBudget.footprint() < MemoryBudget.processBytes, "\(s.name)")
        }
        withExtendedLifetime(ring) {}
    }

    @Test func theListHoldsWhatTheWindowsSay() {
        var found = 0, all = 0
        for s in Self.screens {
            let (elements, lines, _) = s.read(accurate: false), q = s.quality(elements, lines: lines ?? [])
            found += q.inList; all += q.texts
            #expect(elements.count <= Config.maxElements, "\(s.name)")
            #expect(!elements.contains { $0.secure && $0.fromPixels == true }, "\(s.name)")
        }
        #expect(all > 300)
        #expect(Double(found) / Double(all) >= 0.97, "\(found) of \(all) texts")
    }

    @Test func idsHoldWhenAScreenIsReadTwice() {
        for s in Self.screens {
            var t = ElementTracker()
            let list = s.read(accurate: false).elements
            let a = t.assignIds(list, window: s.name), b = t.assignIds(list, window: s.name)
            #expect(a == b, "\(s.name)")
            #expect(Set(a.map(\.id)).count == a.count, "\(s.name)")
        }
    }
}
