import Foundation
import Testing
@testable import JevCore

struct CaptureLimitsTests {
    struct Item: RingItem { var id: Int; var byteCount: Int }

    @Test func ringKeepsTheNewestByCount() {
        let ring = FrameRing<Item>(maxCount: 3, maxBytes: 1000)
        for i in 1...5 { ring.append(Item(id: i, byteCount: 10)) }
        #expect(ring.all.map(\.id) == [3, 4, 5])
        #expect(ring.latest?.id == 5)
        ring.trim(to: 1)
        #expect(ring.all.map(\.id) == [5])
        ring.removeAll()
        #expect(ring.latest == nil)
    }

    @Test func ringKeepsWithinItsBytes() {
        let ring = FrameRing<Item>(maxCount: 10, maxBytes: 100)
        for i in 1...4 { ring.append(Item(id: i, byteCount: 40)) }
        #expect(ring.all.map(\.id) == [3, 4])
        #expect(ring.byteCount == 80)
        #expect(!ring.append(Item(id: 9, byteCount: 101)), "a frame over the whole budget is refused")
        #expect(ring.all.map(\.id) == [3, 4])
    }

    @Test func fullRingOfTheLargestFramesFitsTheBudget() {
        for (w, h) in [(1440.0, 900.0), (1920, 1080), (2560, 1440), (5120, 2880), (1080, 1920), (3000, 3000)] {
            let s = MemoryBudget.frameSize(width: w, height: h)
            #expect(max(s.width, s.height) <= MemoryBudget.maxFrameSide)
            #expect(s.width * s.height * 4 <= MemoryBudget.ringBytes, "at least one frame fits")
            #expect(abs(Double(s.width) / Double(s.height) - w / h) < 0.01)
        }
        #expect(MemoryBudget.frameSize(width: 1440, height: 900) == (1440, 900), "never enlarged")
    }

    @Test func footprintIsReported() { #expect(MemoryBudget.footprint() > 1_000_000) }

    static let notes = WindowInfo(id: 1, bundleId: "com.apple.Notes", title: "Notes")
    static let vault = WindowInfo(id: 2, bundleId: "com.1password.1password", title: nil)
    static let secretTab = WindowInfo(id: 3, bundleId: "com.google.Chrome", title: "New Tab - Google Chrome (Incognito)")

    @Test func blackoutHidesByAppAndByTitle() {
        let b = Blackout()
        #expect(b.hidden(in: [Self.notes, Self.vault, Self.secretTab]) == [2, 3])
        #expect(Blackout(apps: [], titleTerms: ["notes"]).covers(bundleId: nil, title: "My NOTES"))
        #expect(!b.covers(bundleId: nil, title: nil))
    }

    @Test func aFrameIsDroppedUntilTheFilterCoversANewBlackoutWindow() {
        let b = Blackout()
        #expect(b.check(windows: [Self.notes], excluded: []) == .keep)
        #expect(b.check(windows: [Self.notes, Self.vault], excluded: []) == .drop(exclude: [2]))
        #expect(b.check(windows: [Self.notes, Self.vault], excluded: [2]) == .keep)
        #expect(b.check(windows: [Self.vault, Self.secretTab], excluded: [2]) == .drop(exclude: [2, 3]), "windows already covered stay covered")
    }

    @Test func anExcludedAppCoversTheWindowsItOpensLater() {
        let b = Blackout(), popup = WindowInfo(id: 9, bundleId: "com.1password.1password", title: nil, pid: 40)
        #expect(b.check(windows: [Self.notes, popup], excluded: [], excludedApps: [40]) == .keep)
        #expect(b.check(windows: [Self.notes, popup], excluded: [], excludedApps: [41]) == .drop(exclude: [9]), "started again: another process")
    }

    @Test func aFrameIsDroppedWhenTheWindowCameAndWentBeforeItArrived() {
        var w = BlackoutWatch()
        #expect(w.allows(frameAt: 10))
        w.saw(at: 10)                                    // closed before the next look at 10.15
        #expect(!w.allows(frameAt: 9.9), "taken just before the sighting")
        #expect(!w.allows(frameAt: 10.1))
        #expect(!w.allows(frameAt: 10 + BlackoutWatch.interval), "it may have been open until the next look")
        #expect(w.allows(frameAt: 10 + BlackoutWatch.margin + 0.01))
        w.saw(at: 8)
        #expect(!w.allows(frameAt: 10.1), "an older sighting does not shorten it")
    }
}
