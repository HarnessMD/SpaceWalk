import Foundation

/// One step the agent asks the executor to take. Targets are element ids from the element list,
/// never raw coordinates: phase 2 has no path for a click that is not on a known element.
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

    public var label: String {
        switch self {
        case .click(let id, let b): return b == .left ? "click \(id)" : "\(b.rawValue)-click \(id)"
        case .type(let t, let id): return "type \(t.count) chars" + (id.map { " into \($0)" } ?? "")
        case .key(let k): return "press \(k.label)"
        case .holdModifiers(let m): return "hold \(m.label)"
        case .releaseModifiers(let m): return "release \(m.label)"
        case .scroll(let n, let id): return "scroll \(n)" + (id.map { " at \($0)" } ?? "")
        }
    }

    public var elementId: String? {
        switch self {
        case .click(let id, _): return id
        case .type(_, let id), .scroll(_, let id): return id
        case .key, .holdModifiers, .releaseModifiers: return nil
        }
    }
}

/// The app in front, as the gate needs it.
public struct FrontApp: Codable, Sendable, Equatable {
    public var bundleId: String
    public var name: String
    public init(bundleId: String, name: String) { self.bundleId = bundleId; self.name = name }
}

/// The phase 2 stand-in for perception (phase 1, Jim): what the executor and gate can ask about
/// the current screen. Phase 1's element list will conform to this.
public protocol ElementLookup: Sendable {
    /// The element with this id on the freshest snapshot, or nil if it is gone.
    func element(id: String) async -> Element?
    /// The element with keyboard focus, if any.
    func focusedElement() async -> Element?
    func frontApp() async -> FrontApp?
}

/// A fixed element list. Tests, and the stub until phase 1 lands.
public struct StaticElementLookup: ElementLookup {
    public var elements: [Element]
    public var focusedId: String?
    public var app: FrontApp?
    public init(_ elements: [Element], focusedId: String? = nil, app: FrontApp? = nil) {
        self.elements = elements; self.focusedId = focusedId; self.app = app
    }
    public func element(id: String) async -> Element? { elements.first { $0.id == id } }
    public func focusedElement() async -> Element? { focusedId.flatMap { id in elements.first { $0.id == id } } }
    public func frontApp() async -> FrontApp? { app }
}
