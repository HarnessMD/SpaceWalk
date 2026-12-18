import Foundation
import Testing
@testable import JevCore

/// The catalog router, measured on the catalog's own examples (each left out of the index it is tested on)
/// and on requests written apart from the catalog. Prints the numbers; fails only below the floors.
struct RouterTests {
    static let router = Router()
    static let apps = [Config.AppEntry(option: "spotify", name: "Spotify", bundleId: Config.spotifyID, spoken: "spotify"),
                       Config.AppEntry(option: "slack", name: "Slack", bundleId: "com.tinyspeck.slackmacgap", spoken: "slack")]
    static let chrome = "com.google.Chrome"

    /// A screen where the workflow's scope holds.
    static func context(_ scope: String) -> ScreenContext {
        if scope == "browser" { return ScreenContext(bundleId: chrome, appName: "Chrome", host: "example.com") }
        if scope.hasPrefix("host:") { return ScreenContext(bundleId: chrome, appName: "Chrome", host: String(scope.dropFirst(5))) }
        if scope.hasPrefix("bundle:") { return ScreenContext(bundleId: String(scope.dropFirst(7))) }
        if scope == "editor" { return ScreenContext(bundleId: "com.apple.TextEdit", editableFocus: true) }
        return ScreenContext(bundleId: "com.apple.TextEdit")
    }

    static func percentile(_ xs: [Double], _ p: Double) -> Double {
        let s = xs.sorted()
        return s[min(s.count - 1, Int(Double(s.count) * p))]
    }

    @Test func catalogExamplesLeftOut() { catalogExamplesLeftOut(Self.router, label: "lexical") }

    func catalogExamplesLeftOut(_ router: Router, label: String) {
        let resolver = SlotResolver(apps: Self.apps)
        var n = 0, ruled = 0, ruledRight = 0, top1 = 0, top3 = 0, top12 = 0, ms: [Double] = []
        var wrong: [String] = []
        var example = 0
        for entry in router.catalog.entries {
            for say in entry.say {
                defer { example += 1 }
                n += 1
                let route = router.route(say, screen: Self.context(entry.scope), resolver: resolver, excluding: example)
                ms.append(route.ms)
                if let rule = route.rule {
                    ruled += 1
                    if rule.id == entry.id { ruledRight += 1 } else { wrong.append("\(say) → \(rule.id) (want \(entry.id))") }
                }
                let ids = route.shortlist.map(\.id)
                if ids.first == entry.id { top1 += 1 }
                if ids.prefix(3).contains(entry.id) { top3 += 1 }
                if ids.contains(entry.id) { top12 += 1 }
            }
        }
        func pct(_ a: Int, _ b: Int) -> String { String(format: "%.1f%%", 100 * Double(a) / Double(max(b, 1))) }
        print("ROUTER [\(label)] catalog (left out): \(n) examples, \(router.catalog.entries.count) workflows")
        print("ROUTER tier A: matched \(ruled) (\(pct(ruled, n))), right \(ruledRight) (precision \(pct(ruledRight, ruled)))")
        print("ROUTER shortlist: top-1 \(pct(top1, n)), top-3 \(pct(top3, n)), top-12 \(pct(top12, n))")
        print(String(format: "ROUTER latency ms: p50 %.2f, p95 %.2f, max %.2f", Self.percentile(ms, 0.5), Self.percentile(ms, 0.95), ms.max() ?? 0))
        for w in wrong.prefix(40) { print("ROUTER tier A wrong: \(w)") }
        #expect(Double(ruledRight) >= 0.9 * Double(ruled))
        #expect(Double(top12) >= 0.75 * Double(n))
        #expect(Self.percentile(ms, 0.95) < 30)
    }

    struct Case: Sendable {
        var say: String, id: String, scope: String = "any", slots: [String: String] = [:]
    }

    static let held: [Case] = [
        Case(say: "open spotify", id: "app.open", slots: ["app": "Spotify"]),
        Case(say: "quit slack please", id: "app.quit"),
        Case(say: "close the tab", id: "web.close", scope: "browser"),
        Case(say: "open a new tab", id: "web.new", scope: "browser"),
        Case(say: "go to the third tab", id: "web.number", scope: "browser", slots: ["index": "3"]),
        Case(say: "switch to tab 2", id: "web.number", scope: "browser", slots: ["index": "2"]),
        Case(say: "scroll down a bit", id: "web.scroll", scope: "browser"),
        Case(say: "refresh the page", id: "web.reload", scope: "browser"),
        Case(say: "go back a page", id: "web.back", scope: "browser"),
        Case(say: "Google best pizza near me", id: "google.search", slots: ["query": "best pizza near me"]),
        Case(say: "search YouTube for guitar lessons", id: "yt.search", slots: ["query": "guitar lessons"]),
        Case(say: "play Bohemian Rhapsody on Spotify", id: "spotify.play", slots: ["track": "Bohemian Rhapsody"]),
        Case(say: "type See you at 5, Sam!", id: "edit.type", scope: "editor", slots: ["text": "See you at 5, Sam"]),
        Case(say: "copy that", id: "edit.copy"),
        Case(say: "undo", id: "edit.undo"),
        Case(say: "set the volume to 30 percent", id: "sys.volume", slots: ["percent": "30"]),
        Case(say: "turn off wifi", id: "sys.wifi", slots: ["state": "off"]),
        Case(say: "remind me to buy milk tomorrow at 6 pm", id: "rem.due"),
        Case(say: "set a timer for five minutes", id: "timer.start", slots: ["duration": "300"]),
        Case(say: "take a screenshot", id: "capture.screen"),
        Case(say: "open my downloads", id: "file.place", slots: ["place": "downloads"]),
        Case(say: "open the Invoices folder", id: "file.folder", slots: ["folder": "Invoices"]),
        Case(say: "what's the weather in Paris", id: "weather.now", slots: ["location": "Paris"]),
        Case(say: "show my calendar for tomorrow", id: "cal.date"),
        Case(say: "zoom in", id: "web.zoom", scope: "browser", slots: ["direction": "in"]),
        Case(say: "find shipping on this page", id: "web.find", scope: "browser", slots: ["query": "shipping"]),
        Case(say: "click the Sign in button", id: "web.button", scope: "browser", slots: ["label": "Sign in"]),
        Case(say: "open github dot com", id: "web.visit", scope: "browser", slots: ["domain": "github.com"]),
        Case(say: "make a folder called Receipts", id: "file.new", slots: ["name": "Receipts"]),
        Case(say: "lock the screen", id: "sys.lock"),
        Case(say: "mute me in zoom", id: "zoom.mute"),
        Case(say: "go to desktop three", id: "app.space_number", slots: ["index": "3"]),
        Case(say: "minimize this window", id: "app.minimize"),
        Case(say: "snap this window to the left", id: "app.tile", slots: ["side": "left"]),
        Case(say: "search Gmail for receipts", id: "gmail.search", slots: ["query": "receipts"]),
        Case(say: "create a note called Groceries", id: "note.new", slots: ["title": "Groceries"]),
        Case(say: "dictate meet me at the cafe and bring the keys", id: "edit.dictate", scope: "editor"),
        Case(say: "go full screen", id: "app.full"),
        Case(say: "how much battery do I have left", id: "sys.battery"),
        Case(say: "what's my next meeting", id: "cal.next"),
        Case(say: "open the first result", id: "google.first", scope: "host:google.com"),
        Case(say: "turn the volume down", id: "sys.adjust", slots: ["direction": "down"]),
        Case(say: "bookmark this", id: "web.bookmark", scope: "browser"),
        Case(say: "start my focus playlist on spotify", id: "spotify.playlist"),
        Case(say: "show me unread emails in gmail", id: "gmail.unread"),
    ]

    @Test func writtenApartFromTheCatalog() {
        var top1 = 0, top3 = 0, ruled = 0, ruledRight = 0, slotsRight = 0, slotCases = 0
        for c in Self.held {
            let route = Self.router.route(c.say, screen: Self.context(c.scope), apps: Self.apps)
            let ids = route.shortlist.map(\.id)
            if ids.first == c.id { top1 += 1 }
            if ids.prefix(3).contains(c.id) { top3 += 1 }
            if let rule = route.rule {
                ruled += 1
                if rule.id == c.id { ruledRight += 1 } else { print("ROUTER held-out wrong rule: \(c.say) → \(rule.id)") }
            }
            if !c.slots.isEmpty {
                slotCases += 1
                let got = route.shortlist.first { $0.id == c.id }?.slots ?? [:]
                if c.slots.allSatisfy({ got[$0.key] == $0.value }) { slotsRight += 1 } else { print("ROUTER held-out slots: \(c.say) → \(got)") }
            }
            if ids.first != c.id { print("ROUTER held-out top: \(c.say) → \(ids.prefix(3)) (want \(c.id))") }
        }
        print("ROUTER held-out: \(Self.held.count) requests, top-1 \(top1), top-3 \(top3), tier A \(ruled) (right \(ruledRight)), slots right \(slotsRight)/\(slotCases)")
        #expect(ruledRight == ruled)
        #expect(top3 * 10 >= Self.held.count * 8)
    }

    @Test func constraintsAndSlots() throws {
        let r = Self.router
        // "close this tab" is a browser command: not on a plain app.
        #expect(r.route("close this tab", screen: Self.context("browser")).rule?.id == "web.close")
        #expect(r.route("close this tab", screen: ScreenContext(bundleId: "com.apple.finder")).rule == nil)
        #expect(r.route("quit Notes", screen: Self.context("any")).rule?.id == "app.quit")
        // Dates in the local time zone.
        let tz = TimeZone(identifier: "Asia/Kolkata")!
        var c = Calendar(identifier: .gregorian); c.timeZone = tz
        let now = c.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 21))!   // a Friday
        let route = r.route("remind me to call Jo tomorrow at nine in the morning", screen: Self.context("any"), now: now, timeZone: tz)
        #expect(route.rule?.id == "rem.due")
        #expect(route.rule?.slots["text"] == "call Jo")
        #expect(route.rule?.slots["datetime"] == "2026-12-19T09:00:00+05:30")
        let date = SlotResolver(now: now, timeZone: tz)
        #expect(date.resolve(type: "date", name: "date", said: "next monday", norm: ["next", "monday"]) == "2026-12-21")
        #expect(date.resolve(type: "date", name: "date", said: "may tenth", norm: ["may", "tenth"]) == "2027-05-10")
        #expect(r.keepsWhole("take dictation open Notes then close Chrome"))
        #expect(!r.keepsWhole("open Notes then close Chrome"))
    }
}
