import Foundation
import Testing
@testable import JevCore

struct StepCandidatesTests {
    static func element(_ id: String, _ text: String, role: String = "button", editable: Bool = false, secure: Bool = false, pixels: Bool? = nil) -> Element {
        Element(id: id, role: role, text: text, where: "center", editable: editable, secure: secure, frame: Frame(x: 0, y: 0, width: 80, height: 24), fromPixels: pixels)
    }
    static func screen(_ elements: [Element], app: String = "com.apple.Notes", focused: FocusedField? = nil, withheld: [Element] = [], menus: [MenuItem] = []) -> Observation {
        Observation(snapshotId: "s1", takenAt: 0, app: AppIdentity(name: "App", bundleId: app, pid: 1), focusedField: focused, elements: elements,
                    withheld: withheld, menus: menus, truncated: false, tookMs: 0)
    }
    static func build(_ words: String, _ o: Observation, cap: Int = StepCandidates.cap) -> [Candidate] {
        StepCandidates.build(from: o, words: words, spans: Spans.extract(from: words), cap: cap)
    }
    static func clicked(_ c: [Candidate]) -> [String] { c.compactMap { if case .clickElement(let id) = $0.action { id } else { nil } } }

    @Test func offersLabelledControlsAndNothingForbidden() {
        let o = Self.screen([Self.element("e01", "New Folder"), Self.element("e02", ""), Self.element("e03", "Delete"), Self.element("e04", "Just text", role: "text"),
                             Self.element("e05", "Password", role: "textbox", editable: true, secure: true), Self.element("e06", "Export", role: "text", pixels: true)],
                            withheld: [Self.element("w01", "Send")])
        let c = Self.build("click new folder", o)
        #expect(Self.clicked(c) == ["e01", "e06"])
        #expect(!c.contains { $0.targetElementId == "e05" || $0.targetElementId == "w01" })
        #expect(c.allSatisfy { $0.snapshotId == "s1" } && Set(c.map(\.id)).count == c.count)
        #expect(c.first { $0.targetElementId == "e01" }?.label == "New Folder")
    }

    @Test func typedTextIsAlwaysTheUsersWords() {
        let o = Self.screen([Self.element("e01", "Title", role: "textbox", editable: true), Self.element("e02", "Body", role: "textbox", editable: true)])
        let words = "type buy olive oil"
        let typed = Self.build(words, o).filter { if case .typeText = $0.action { true } else { false } }
        #expect(typed.map(\.targetElementId) == ["e01", "e02"])
        #expect(typed.allSatisfy { c in Spans.extract(from: words).payload(text: c.payload ?? "") != nil && words.contains(c.payload ?? "?") })
    }

    @Test func deniedAndUnlabelledFieldsAreNotOffered() {
        // Perception withholds denied controls already; this holds even if one gets through.
        let o = Self.screen([Self.element("e01", "Title", role: "textbox", editable: true), Self.element("e02", "", role: "textbox", editable: true),
                             Self.element("e03", "Delete", role: "textbox", editable: true)])
        func typed(_ o: Observation) -> [String?] { Self.build("type hello", o).filter { $0.action.kind == "type_text" }.map(\.targetElementId) }
        #expect(typed(o) == ["e01"])
        #expect(typed(Self.screen([], focused: FocusedField(role: "textarea"))) == [nil], "where the caret is, without a label")
        #expect(typed(Self.screen([], focused: FocusedField(role: "textbox", label: "Delete"))).isEmpty)
    }

    @Test func aFocusedPasswordFieldIsNeverTypedInto() {
        let o = Self.screen([], focused: FocusedField(role: "textbox", secure: true))
        let kinds = Self.build("type hunter2", o).map(\.action.kind)
        #expect(!kinds.contains("type_text") && !kinds.contains("press_enter"))
    }

    @Test func appsAndSearchesComeFromTheWords() {
        let o = Self.screen([])
        #expect(Self.build("open chrome please", o).contains { $0.action == .openApp(bundleId: "com.google.Chrome", name: "Google Chrome") })
        #expect(!Self.build("open notes", o).contains { $0.action.kind == "open_app" }, "already there")
        #expect(!Self.build("open system settings", o).contains { $0.action.kind == "open_app" })
        let search = Self.build("search wikipedia for ada & bob", o).compactMap { c -> String? in if case .webSearch(let url, _, "wikipedia") = c.action { url } else { nil } }
        #expect(!search.isEmpty && search.allSatisfy { $0.hasPrefix("https://en.wikipedia.org/") && !$0.contains("& ") && !$0.contains(" ") })
        #expect(!Self.build("scroll down", o).contains { $0.action.kind == "web_search" })
    }

    @Test func insideADeniedAppOnlyLeavingItIsOffered() {
        let o = Self.screen([Self.element("e01", "Run")], app: "com.apple.Terminal", menus: [MenuItem(id: "m01", path: "Shell › New Window")])
        #expect(Set(Self.build("open notes in a new window", o).map(\.action.kind)) == ["open_app"])
    }

    @Test func menuCommandsMatchTheWordsAndTheDenyList() {
        let o = Self.screen([], menus: [MenuItem(id: "m01", path: "File › New Note"), MenuItem(id: "m02", path: "File › Delete Note"), MenuItem(id: "m03", path: "View › Gallery")])
        let menus = Self.build("make a new note", o).compactMap { c -> String? in if case .menuItem(let id, _) = c.action { id } else { nil } }
        #expect(menus == ["m01"])
    }

    @Test func theCapKeepsWhatTheWordsNameInReadingOrder() {
        let o = Self.screen((1...90).map { Self.element(String(format: "e%02d", $0), $0 == 80 ? "Export as PDF" : "Row \($0)") })
        let c = Self.build("export as pdf", o, cap: 12), ids = Self.clicked(c)
        #expect(c.count == 12 && ids.contains("e80") && ids == ids.sorted())
        #expect(c == Self.build("export as pdf", o, cap: 12), "the same screen gives the same list")
    }
}
