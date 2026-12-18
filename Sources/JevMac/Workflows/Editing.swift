import AppKit
import JevCore

extension BrowserEditTask {
    func focused(_ field: AXUIElement) -> Bool {
        guard let current = AX.focusedElement(pid: pid), CFEqual(field, current),
              let info = AX.focusedField(pid: pid), !info.secure,
              !Config.isDenied(text: info.label ?? ""), AX.bool(field, "AXEditable") != false else { return false }
        return true
    }

    func copy() async throws {
        var selection = AX.focusedElement(pid: pid).flatMap { AX.string($0, kAXSelectedTextAttribute) }
        if selection?.isEmpty != false, AX.focusedField(pid: pid) == nil, Browser.isBrowser(app.bundleId) {
            selection = Browser.webArea(pid: pid).flatMap { AX.string($0, kAXSelectedTextAttribute) }
        }
        guard let selection, !selection.isEmpty else {
            throw WorkflowFailure("selection", "No selected text was available.")
        }
        let board = NSPasteboard.general, count = board.changeCount
        try key(.character("c"))
        try await verify("clipboard", "The selection didn’t copy.") {
            board.changeCount != count && board.string(forType: .string) == selection
        }
    }

    func edit(_ flow: BrowserEditWorkflow) async throws {
        guard let field = AX.focusedElement(pid: pid), focused(field),
              let value = AX.string(field, kAXValueAttribute) else {
            throw WorkflowFailure("field", "No readable text field has focus.")
        }
        switch flow {
        case .selectAll:
            try key(.character("a"))
            try await verify("selection", "Couldn’t verify the selection.") {
                guard focused(field), let range = AX.selectedRange(field) else { return false }
                return range.location == 0 && range.length == value.utf16.count
            }
        case .undo:
            guard let menu = AX.element(AX.app(pid), kAXMenuBarAttribute),
                  let edit = AX.children(menu).first(where: { AX.string($0, kAXTitleAttribute) == "Edit" }),
                  let undo = AX.children(edit).flatMap(AX.children).first(where: { AX.string($0, kAXTitleAttribute)?.hasPrefix("Undo") == true }),
                  AX.bool(undo, kAXEnabledAttribute) == true, focused(field) else {
                throw WorkflowFailure("undo_unavailable", "There’s no available edit to undo.")
            }
            try key(.character("z"))
            try await verify("undo", "Couldn’t verify the undo.") {
                focused(field) && AX.string(field, kAXValueAttribute).map { $0 != value } == true
            }
        case .paste:
            guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else {
                throw WorkflowFailure("clipboard", "There’s no text to paste.")
            }
            try await insert(text, in: field, paste: true)
        case .type(let text):
            let info = AX.focusedField(pid: pid)
            let search = [info?.label, info?.placeholder].compactMap { $0 }.contains { $0.localizedCaseInsensitiveContains("search") }
            try await insert(text, in: field, replace: search || info?.role == "searchfield")
        case .dictate(let text):
            try await insert(text, in: field)
        default: preconditionFailure("Unexpected editing command")
        }
    }

    /// AX ranges are UTF-16. Verify the exact resulting value, including both sides of the selection.
    func insert(_ text: String, in field: AXUIElement, replace: Bool = false, paste: Bool = false) async throws {
        guard focused(field), let value = AX.string(field, kAXValueAttribute),
              paste || !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw WorkflowFailure("unwritable", "Couldn’t safely insert the text.")
        }
        if replace, !value.isEmpty {
            try key(.character("a"))
            try await verify("replace", "Couldn’t select the old text.") {
                guard focused(field), let r = AX.selectedRange(field) else { return false }
                return r.location == 0 && r.length == value.utf16.count
            }
        }
        guard let range = AX.selectedRange(field), range.location >= 0, range.length >= 0,
              range.location <= value.utf16.count, range.length <= value.utf16.count - range.location,
              let selection = Range(NSRange(location: range.location, length: range.length), in: value),
              focused(field), AX.string(field, kAXValueAttribute) == value else {
            throw WorkflowFailure("caret", "Couldn’t verify the insertion point.")
        }
        let expected = value.replacingCharacters(in: selection, with: text)
        if paste {
            guard NSPasteboard.general.string(forType: .string) == text else { throw WorkflowFailure("clipboard", "The clipboard changed.") }
            try key(.character("v"))
        } else {
            for part in text.chunked(16) {
                try checkWindow()
                guard focused(field) else { throw WorkflowFailure("focus", "The text field changed.") }
                let down = try CGEventFactory.make(.text(part)), up = try CGEventFactory.textUp(part)
                down.postToPid(pid)
                up.postToPid(pid)
                try await Task.sleep(for: .milliseconds(12))
            }
        }
        try await verify("value", "Couldn’t verify the inserted text.") {
            focused(field) && AX.string(field, kAXValueAttribute) == expected
        }
    }
}
