import Foundation
import Testing
@testable import JevCore
@testable import JevMac

/// A task keeps to its own app while the user is in another one.
struct PinnedAppTests {
    // Above the highest pid macOS gives out, so accessibility finds nothing there.
    static let notes = AppIdentity(name: "Notes", bundleId: "com.apple.Notes", pid: 900_001)
    static let mail = AppIdentity(name: "Mail", bundleId: "com.apple.mail", pid: 900_002)

    static func perception(running: [AppIdentity], blackout: Blackout = Blackout()) -> MacPerception {
        MacPerception(blackout: blackout, apps: AppLookup(frontmost: { mail }, running: { pid in running.first { $0.pid == pid } }))
    }

    @Test func thePinnedAppIsReadWhileAnotherIsInFront() async {
        let p = Self.perception(running: [Self.notes, Self.mail])
        #expect(await p.observe().app == Self.mail)
        let o = await p.observe(app: Self.notes)
        #expect(o.app == Self.notes && !o.unavailable)
        #expect(await p.observe(app: nil).app == Self.mail, "the pin goes with the call, and no old answer is given for another app")
    }

    @Test func aPinnedAppThatHasGoneIsNeverReplaced() async {
        let o = await Self.perception(running: [Self.mail]).observe(app: Self.notes)
        #expect(o.unavailable && o.app == Self.notes && o.elements.isEmpty && o.menus.isEmpty)
    }

    @Test func aPidUsedAgainByAnotherAppCountsAsGone() async {
        var other = Self.mail; other.pid = Self.notes.pid
        #expect(await Self.perception(running: [other]).observe(app: Self.notes).unavailable)
    }

    @Test func withoutABundleIdTheNameMustMatch() async {
        let tool = AppIdentity(name: "Tool", bundleId: "", pid: 900_003), other = AppIdentity(name: "Other", bundleId: "", pid: 900_003)
        #expect(await !Self.perception(running: [tool]).observe(app: tool).unavailable)
        #expect(await Self.perception(running: [other]).observe(app: tool).unavailable)
    }

    @Test func blackoutHoldsForThePinnedApp() async {
        let o = await Self.perception(running: [Self.notes], blackout: Blackout(apps: ["com.apple.Notes"])).observe(app: Self.notes)
        #expect(o.app == Self.notes && !o.unavailable && o.elements.isEmpty && o.menus.isEmpty && o.focusedField == nil)
    }
}
