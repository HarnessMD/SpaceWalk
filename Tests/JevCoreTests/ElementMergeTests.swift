import Foundation
import Testing
@testable import JevCore

struct ElementMergeTests {
    static let window = Frame(x: 100, y: 100, width: 800, height: 600)

    static func control(_ text: String, role: String = "button", secure: Bool = false, editable: Bool = false, _ x: Double, _ y: Double, _ w: Double = 100, _ h: Double = 24) -> Element {
        Element(id: "", role: role, text: text, where: "center", editable: editable, secure: secure, frame: Frame(x: x, y: y, width: w, height: h))
    }
    static func line(_ text: String, confidence: Double = 1, _ x: Double, _ y: Double, _ w: Double = 60, _ h: Double = 14) -> TextLine {
        TextLine(text: text, confidence: confidence, frame: Frame(x: x, y: y, width: w, height: h))
    }
    static func merge(_ c: [Element], shields: [Frame] = [], _ l: [TextLine], max: Int = 100) -> [Element] {
        ElementMerge.merge(c, shields: shields, lines: l, window: window, maxElements: max).elements
    }

    @Test func textOnAControlIsNotListedTwice() {
        let out = Self.merge([Self.control("Save", 200, 200)], [Self.line("Save", 210, 205), Self.line("Total: 42", 200, 300)])
        #expect(out.map(\.text) == ["Save", "Total: 42"])
        #expect(out.map(\.role) == ["button", "text"])
        #expect(out[0].fromPixels == nil && out[1].fromPixels == true)
    }

    @Test func textFillsInAMissingLabel() {
        let out = Self.merge([Self.control("", 200, 200, 100, 60)], [Self.line("Export", 210, 205), Self.line("as PDF", 210, 230)])
        #expect(out.map(\.text) == ["Export as PDF"])
        #expect(out[0].fromPixels == true)
    }

    @Test func privateAndWithheldTextStaysOut() {
        let password = Self.control("Password", role: "securetextfield", secure: true, editable: true, 200, 200, 200)
        let note = Self.control("", role: "textarea", editable: true, 200, 300, 200, 100)
        let out = Self.merge([password, note], shields: [Self.control("Send", 600, 600).frame],
                             [Self.line("hunter2", 210, 205), Self.line("dear diary", 210, 320), Self.line("Send", 610, 605)])
        #expect(out.map(\.text) == ["Password", ""], "no field content, and no denied control under another name")
    }

    @Test func exactTextFromAccessibilityBeatsRecognisedText() {
        let out = ElementMerge.merge([], shields: [], texts: [Self.line("Olive oil", 200, 200)], lines: [Self.line("0live oll", 201, 201), Self.line("Bread", 200, 260)], window: Self.window).elements
        #expect(out.map(\.text) == ["Olive oil", "Bread"])
        #expect(out.map(\.fromPixels) == [nil, true])
    }

    @Test func noiseAndOtherWindowsAreLeftOut() {
        let out = Self.merge([], [Self.line("blurry", confidence: 0.1, 200, 200), Self.line("•••", 200, 220), Self.line("Behind", 20, 20)])
        #expect(out.isEmpty)
    }

    @Test func aBackgroundControlDoesNotSwallowText() {
        let out = Self.merge([Self.control("", role: "group", 100, 100, 800, 600)], [Self.line("Heading", 200, 200)])
        #expect(out.map(\.text) == ["", "Heading"])
    }

    @Test func controlsWinWhenTheListIsFull() {
        let out = Self.merge([Self.control("A", 200, 400), Self.control("B", 200, 500)], [Self.line("one", 200, 200), Self.line("two", 200, 250)], max: 3)
        #expect(out.map(\.text) == ["one", "A", "B"])
    }

    @Test func idsStayWithTheirElements() {
        var t = ElementTracker()
        let first = t.assignIds([Self.control("A", 200, 200), Self.control("B", 200, 300)], window: "w")
        #expect(first.map(\.id) == ["e01", "e02"])
        let second = t.assignIds([Self.control("New", 200, 100), Self.control("A", 204, 206), Self.control("B", 200, 300)], window: "w")
        #expect(second.map(\.id) == ["e03", "e01", "e02"], "a new control does not shift the others")
        let moved = t.assignIds([Self.control("A", 260, 206), Self.control("C", 200, 300)], window: "w")
        #expect(moved.map(\.id) == ["e04", "e05"], "moved too far, or renamed: a new id")
        let other = t.assignIds([Self.control("C", 200, 300)], window: "other")
        #expect(other.map(\.id) == ["e06"], "ids are not reused in another window")
    }

    @Test func closeTwinsGetNewIds() {
        var t = ElementTracker()
        let first = [Self.control("Edit", 200, 200), Self.control("Edit", 200, 208)]
        #expect(t.assignIds(first, window: "w").map(\.id) == ["e01", "e02"])
        #expect(t.assignIds(first, window: "w").map(\.id) == ["e01", "e02"], "the same screen read again")
        #expect(t.assignIds([Self.control("Edit", 200, 208)], window: "w").map(\.id) == ["e03"], "either one could have gone")
    }

    /// Rows of a name and a "Delete" button, `pitch` points apart, starting at row `first`.
    static func rows(_ first: Int, pitch: Double, named: Bool = true) -> [Element] {
        (0..<3).flatMap { i -> [Element] in
            let y = 200 + Double(i) * pitch
            let delete = control("Delete", 400, y, 60, 10)
            return named ? [control("File \(first + i)", role: "row", 200, y, 150, 10), delete] : [delete]
        }
    }

    @Test(arguments: [10.0, 12, 24, 40]) func anIdNeverMovesToTheNextRow(pitch: Double) {
        var t = ElementTracker()
        let before = t.assignIds(Self.rows(1, pitch: pitch), window: "w")
        let after = t.assignIds(Self.rows(2, pitch: pitch), window: "w")     // scrolled by one row
        #expect(Set(before.map(\.id)).isDisjoint(with: after.filter { $0.text == "Delete" }.map(\.id)))
    }

    @Test func repeatedLabelsKeepTheirIdsWhenTheirRowsStay() {
        var t = ElementTracker()
        let before = t.assignIds(Self.rows(1, pitch: 40), window: "w")
        let after = t.assignIds(Self.rows(1, pitch: 40) + [Self.control("New", 200, 600)], window: "w")
        #expect(after.prefix(6).map(\.id) == before.map(\.id))
    }

    @Test func repeatedLabelsWithNothingBesideThemGetNewIds() {
        var t = ElementTracker()
        let before = t.assignIds(Self.rows(1, pitch: 40, named: false), window: "w")
        let after = t.assignIds(Self.rows(1, pitch: 40, named: false) + [Self.control("New", 200, 600)], window: "w")
        #expect(Set(before.map(\.id)).isDisjoint(with: after.map(\.id)))
    }

    @Test func aDifferentSizeOrContainerIsADifferentElement() {
        var t = ElementTracker()
        var inbox = Self.control("Open", 200, 200); inbox.container = "Inbox"
        _ = t.assignIds([inbox, Self.control("Save", 400, 200, 100, 24)], window: "w")
        var archive = inbox; archive.container = "Archive"
        #expect(t.assignIds([archive, Self.control("Save", 390, 200, 130, 24)], window: "w").map(\.id) == ["e03", "e04"])
    }

    @Test func aLargeDocumentBodyIsNotRead() {
        let body = Self.control("", role: "textarea", editable: true, 100, 140, 800, 560)
        let out = Self.merge([body], [Self.line("dear diary", 120, 300), Self.line("Untitled", 400, 110)])
        #expect(Set(out.map(\.text)) == ["", "Untitled"])
    }

    @Test func aLineThatRunsIntoAFieldIsLeftOut() {
        let field = Frame(x: 300, y: 200, width: 60, height: 24)
        let out = Self.merge([], shields: [field], [Self.line("Password hunter2", 200, 205, 130), Self.line("Account", 200, 183, 130), Self.line("User name", 200, 260, 130)])
        #expect(out.map(\.text) == ["Account", "User name"], "the line above only touches the field's edge")
    }

    @Test func labelsReportedByAccessibilityMayTouchAField() {
        let out = ElementMerge.merge([], shields: [Frame(x: 300, y: 200, width: 200, height: 24)], texts: [Self.line("Name:", 260, 205, 45)], lines: [], window: Self.window).elements
        #expect(out.map(\.text) == ["Name:"])
    }

    @Test func aDeniedLabelReadFromPixelsIsWithheld() {
        let bare = Self.control("", 200, 200), twoLines = Self.control("", 400, 200, 100, 60), long = Self.control("", role: "row", 200, 400, 600)
        let lines = [Self.line("Resend", 210, 205), Self.line("Empty", 410, 205), Self.line("Trash", 410, 230),
                     Self.line(String(repeating: "word ", count: 14) + "delete", 210, 405, 400), Self.line("Send", 200, 500), Self.line("Total: 42", 200, 550)]
        let out = ElementMerge.merge([bare, twoLines, long, Self.control("Save", 600, 500)], shields: [], lines: lines, window: Self.window)
        #expect(out.elements.map(\.text) == ["Save", "Total: 42"], "a control, a label on two lines, one past the length limit, and bare text")
        #expect(out.withheld.count == 4 && out.withheld.allSatisfy { $0.fromPixels == true })
    }

    @Test func textReportedByAccessibilityMayMentionADeniedWord() {
        let out = ElementMerge.merge([], shields: [], texts: [Self.line("Wallet & Apple Pay", 200, 200)], lines: [], window: Self.window)
        #expect(out.elements.count == 1 && out.withheld.isEmpty)
    }
}
