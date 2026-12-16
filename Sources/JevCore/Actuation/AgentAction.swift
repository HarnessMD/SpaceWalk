import Foundation

/// The executor's own vocabulary, below the `Executing` seam (docs/SEAMS.md): what one
/// `Candidate` becomes once code has built it. Not a seam: nothing outside the executor makes
/// these except tests. Targets are element ids from the `Observation`, never raw coordinates.
public enum AgentAction: Codable, Sendable, Equatable {
    case click(elementId: String, button: MouseButton = .left)
    /// Type text. With an element id, the element is clicked first to focus it.
    case type(text: String, elementId: String?)
    case key(KeyCombo)
    /// Start holding modifiers for the key presses that follow, until released. Holding is
    /// virtual: it adds flags to later `key` actions and posts nothing on its own. Clicks and
    /// scrolls carry no modifiers, and the gate refuses `type` while any are held.
    case holdModifiers(Modifiers)
    case releaseModifiers(Modifiers)
    case scroll(lines: Int, elementId: String?)
    /// A candidate the event layer does not run itself (open an app, a menu command, a URL). It
    /// still passes the gate, then goes to the inner executor.
    case delegate(Candidate)

    public var label: String {
        switch self {
        case .click(let id, let b): return b == .left ? "click \(id)" : "\(b.rawValue)-click \(id)"
        case .type(let t, let id): return "type \(t.count) chars" + (id.map { " into \($0)" } ?? "")
        case .key(let k): return "press \(k.label)"
        case .holdModifiers(let m): return "hold \(m.label)"
        case .releaseModifiers(let m): return "release \(m.label)"
        case .scroll(let n, let id): return "scroll \(n)" + (id.map { " at \($0)" } ?? "")
        case .delegate(let c): return c.action.summary
        }
    }

    public var isScroll: Bool { if case .scroll = self { return true }; return false }

    public var elementId: String? {
        switch self {
        case .click(let id, _): return id
        case .type(_, let id), .scroll(_, let id): return id
        case .delegate(let c): return c.targetElementId
        case .key, .holdModifiers, .releaseModifiers: return nil
        }
    }
}

extension Observation {
    public func element(id: String) -> Element? { elements.first { $0.id == id } }
}
