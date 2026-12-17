import Foundation

extension StepCandidates {
    /// The loop waits for the screen to settle after opening a list. Resolve its items
    /// afresh on that observation so both clicks pass through the normal safety gate.
    static func choice(_ raw: String, on o: Observation) -> [Candidate]? {
        var words = tokens(SpokenCommand.request(in: raw) ?? raw)
        guard !o.unreadable, let verb = words.first, ["choose", "pick", "tick"].contains(verb) else { return nil }
        words.removeFirst()
        if words.first == "the" { words.removeFirst() }
        let split = words.firstIndex(of: "from") ?? words.endIndex
        let wanted = Array(words.prefix(split))
        let field = Array(words.dropFirst(split + 1).drop(while: { $0 == "the" }))
        guard !wanted.isEmpty else { return [] }
        let controls = o.elements.filter { !$0.secure && !$0.text.isEmpty }
        let lists = controls.filter { ["popupbutton", "combobox", "menubutton"].contains($0.role) && tokens($0.text) == field }
        let choices = controls.filter { e in
            if verb == "tick" { return e.role == "checkbox" && (field.isEmpty || tokens(e.container ?? "") == field) }
            if !field.isEmpty {
                guard ["menuitem", "option", "listitem", "row", "radio"].contains(e.role) else { return false }
                return tokens(e.container ?? "") == field
            }
            return ["radio", "checkbox", "menuitem", "option", "listitem", "row"].contains(e.role)
        }.sorted { a, b in
            a.frame.y == b.frame.y ? a.frame.x < b.frame.x : a.frame.y < b.frame.y
        }
        var matches = choices.filter { tokens($0.text) == wanted }
        if let order = wanted.first, ["first", "second", "last"].contains(order),
           wanted.count == 1 || (wanted.count == 2 && ["one", "option", "item"].contains(wanted.last ?? "")) {
            let index = order == "last" ? choices.count - 1 : order == "second" ? 1 : 0
            matches = choices.indices.contains(index) ? [choices[index]] : []
        }
        if matches.isEmpty { matches = lists }
        guard matches.count == 1, let e = matches.first, !Config.isDenied(text: e.text),
              e.checked != true, e.role != "checkbox" || e.checked == false, e.hasTwin != true, !Policy.closesMoreThanATab(e, transcript: raw) else { return [] }
        return [Candidate(id: "c01", snapshotId: o.snapshotId, action: .clickElement(elementId: e.id),
                          targetElementId: e.id, expectedPostcondition: lists.contains(where: { $0.id == e.id })
                            ? "The options are visible" : "\(e.text) is selected", label: e.text)]
    }
}
