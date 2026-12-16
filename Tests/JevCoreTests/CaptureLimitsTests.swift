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

    static func window(_ id: UInt32, _ title: String?, x: Double = 0, w: Double = 1000, h: Double = 600) -> WindowInfo {
        WindowInfo(id: id, bundleId: "com.apple.Safari", title: title, pid: 7, frame: Frame(x: x, y: 0, width: w, height: h))
    }
    static func says(_ title: String, x: Double = 0) -> ReportedWindow { ReportedWindow(title: title, frame: Frame(x: x, y: 0, width: 1000, height: 600)) }
    static func hidden(_ windows: [WindowInfo], _ reported: [ReportedWindow]?, safari: Bool = true, english: Bool = true) -> Set<UInt32> {
        let b = Blackout()
        return b.hidden(in: b.markPrivate(windows, pid: 7, browser: safari ? "com.apple.Safari" : "com.google.Chrome", reported: reported, english: english))
    }

    /// Titles as macOS 26 gave them on a GitHub Mac.
    @Test func aPrivateSafariWindowIsHiddenThoughItsTitleDoesNotSaySo() {
        let windows = [Self.window(34, "Plain page"), Self.window(39, "Start Page", x: 50), Self.notes]
        #expect(Self.hidden(windows, [Self.says("Plain page"), Self.says("Start Page, Private Browsing", x: 50)]) == [39])
        #expect(Self.hidden(windows, [Self.says("Plain page"), Self.says("Start Page, Navigation privée", x: 50)], english: false) == [39], "in any language")
        #expect(Self.hidden(windows, [Self.says("Plain page"), Self.says("Start Page", x: 50)]).isEmpty)
    }

    @Test func otherBrowsersMayAddWordsToAnOrdinaryTitle() {
        #expect(Self.hidden([Self.window(1, "News")], [Self.says("News - Google Chrome - Work")], safari: false).isEmpty)
        #expect(Self.hidden([Self.window(1, "News")], [Self.says("News - Google Chrome (Incognito)")], safari: false) == [1])
    }

    @Test func aBrowserWindowNobodyCanVouchForIsHidden() {
        let page = Self.window(1, "News"), menu = Self.window(2, nil, x: 40, w: 200, h: 90)
        #expect(Self.hidden([page, menu], nil) == [1, 2], "no answer")
        #expect(Self.hidden([page, menu], []) == [1, 2], "no windows reported, yet there they are")
        #expect(Self.hidden([page, Self.window(3, "New", x: 300), menu], [Self.says("News")]) == [3], "too new to be reported")
        #expect(Self.hidden([page, menu], [Self.says("News"), Self.says("A, Private Browsing", x: 90)]) == [2], "a menu could belong to the private window")
        #expect(Self.hidden([page, Self.window(4, "Bank")], [Self.says("News"), Self.says("Bank, Private Browsing")]) == [1, 4], "one exactly on top of the other")
    }

    @Test func aWindowThatTurnsOutOrdinaryIsLetBackIn() {
        let b = Blackout(), page = Self.window(1, "News")
        #expect(b.leavesOutTooMuch(windows: [page], excluded: [1]))
        #expect(!b.leavesOutTooMuch(windows: [page], excluded: [9]), "a closed window does not matter")
        var secret = page; secret.isPrivate = true
        #expect(!b.leavesOutTooMuch(windows: [secret], excluded: [1]))
    }

    static let browsers = ["com.apple.Safari", "com.google.Chrome", "com.microsoft.edgemac", "org.mozilla.firefox"]

    /// The accessibility walk: with no English words to go by, a browser window is read only when it is
    /// shown to be ordinary.
    @Test(arguments: browsers) func aBrowserWindowThatCannotBeJudgedIsBlackedOutInOtherLanguages(browser: String) {
        let b = Blackout(), app = AppIdentity(name: "Browser", bundleId: browser, pid: 7)
        #expect(b.covers(app: app, title: "Actualités", listed: [], english: false))
        #expect(b.covers(app: app, title: nil, listed: [], english: false))
        #expect(b.covers(app: app, title: "Accueil, Navigation privée", listed: ["Accueil"], english: false))
        #expect(!b.covers(app: app, title: "News", listed: [], english: true))
        #expect(b.covers(app: app, title: "News, Private Browsing", listed: [], english: true))
    }

    /// Titles of private and ordinary windows, some in no language at all: the answer never depends on them.
    @Test(arguments: ["Navigation privée", "Privater Modus", "Navegación privada", "プライベートブラウズ", "隐私浏览", "Приватный просмотр", "التصفح الخاص", "News", "qwzx", ""])
    func outsideEnglishNoTitleMakesABrowserWindowReadable(title: String) {
        let b = Blackout()
        for browser in Self.browsers {
            #expect(b.covers(app: AppIdentity(name: "Browser", bundleId: browser, pid: 7), title: title, listed: [], english: false))
            let marked = b.markPrivate([Self.window(1, title)], pid: 7, browser: browser, reported: [Self.says("Page \(title)")], english: false)
            #expect(b.hidden(in: marked) == [1])
        }
    }

    @Test func onlyAFullEnglishMenuBarCountsAsEnglish() {
        #expect(Blackout.isEnglishMenu(["Apple", "Firefox", "File", "Edit", "View", "History"]))
        for other in [["Apple", "Firefox", "Fichier", "Édition", "Affichage"], ["Apple", "Firefox", "Datei", "Bearbeiten", "Ansicht"],
                      ["Apple", "Safari", "ファイル", "編集", "表示"], ["Apple", "Firefox"], ["Apple", "Firefox", "File"], []] {
            #expect(!Blackout.isEnglishMenu(other))
        }
    }

    @Test func anOrdinarySafariWindowIsReadInEveryLanguage() {
        let b = Blackout(), safari = AppIdentity(name: "Safari", bundleId: "com.apple.Safari", pid: 7)
        #expect(!b.covers(app: safari, title: "Actualités", listed: ["Actualités"], english: false))
        #expect(Self.hidden([Self.window(1, "Actualités")], [Self.says("Actualités")], english: false).isEmpty)
        #expect(Self.hidden([Self.window(1, "Actualités")], [Self.says("Actualités - Google Chrome")], safari: false, english: false) == [1], "Chrome cannot be judged")
    }

    @Test func otherAppsAreReadInEveryLanguage() {
        #expect(!Blackout().covers(app: AppIdentity(name: "Notes", bundleId: "com.apple.Notes", pid: 8), title: "Courses", listed: [], english: false))
    }
}
