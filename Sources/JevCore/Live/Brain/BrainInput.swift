import Foundation

/// Ephemeral execution details. A decoded candidate cannot authorize generated writing or picture input.
enum BrainInput: Sendable, Equatable {
    case writing
    case shortcut(KeyCombo)
    case gesture(WindowGesture)
}

public enum WindowGesture: Codable, Sendable, Equatable {
    case doubleClick, rightClick
    case drag(to: Element)
    case point(ScreenPoint, window: Frame)
}

extension BrainHands {
    static let shortcuts: [String: KeyCombo] = [
        "delete": .named(.delete), "backspace": .named(.delete), "space": .named(.space),
        "cmd+x": .char("x", .command), "cmd+r": .char("r", .command), "cmd+w": .char("w", .command),
        "cmd+shift+t": .char("t", [.command, .shift]), "cmd+shift+z": .char("z", [.command, .shift]),
        "page_up": .named(.pageUp), "page_down": .named(.pageDown),
        "cmd+a": .char("a", .command), "cmd+c": .char("c", .command),
        "cmd+v": .char("v", .command), "cmd+z": .char("z", .command),
        "cmd+f": .char("f", .command), "cmd+l": .char("l", .command),
        "cmd+s": .char("s", .command), "cmd+n": .char("n", .command),
        "cmd+t": .char("t", .command), "cmd+b": .char("b", .command),
        "cmd+i": .char("i", .command), "cmd+k": .char("k", .command),
        "tab": .named(.tab), "shift+tab": .named(.tab, .shift),
        "left": .named(.left), "right": .named(.right), "up": .named(.up), "down": .named(.down),
        "shift+left": .named(.left, .shift), "shift+right": .named(.right, .shift),
        "shift+up": .named(.up, .shift), "shift+down": .named(.down, .shift),
        "shift+opt+left": .named(.left, [.shift, .option]), "shift+opt+right": .named(.right, [.shift, .option]),
        "cmd+shift+left": .named(.left, [.shift, .command]), "cmd+shift+right": .named(.right, [.shift, .command])
    ]

    func permitsDraft(_ text: String, role: String?) -> Bool {
        let bundle = seen.app.bundleId.lowercased()
        guard !LockedListGate.shellApps.contains(bundle), !LockedListGate.isEditorWithTerminal(bundle),
              seen.focusedField?.secure != true, text.count <= 4000 else { return false }
        let multiline = ["axtextarea", "textarea", "text area"].contains(role?.lowercased() ?? "")
        return !text.unicodeScalars.contains {
            CharacterSet.controlCharacters.contains($0) && !(multiline && $0.value == 10)
        }
    }
}

extension Candidate {
    var repeatableKey: Bool {
        guard case .shortcut(let combo) = brainInput, case .named(let key) = combo.key else { return false }
        return [.left, .right, .up, .down, .pageUp, .pageDown, .tab].contains(key)
    }

    func writingField(in screen: Observation) -> String? {
        guard case .typeText = action else { return nil }
        let target = targetElementId.flatMap { screen.element(id: $0) }
        let name = target?.text ?? screen.focusedField?.label ?? screen.focusedField?.placeholder ?? ""
        return screen.app.bundleId + "|" + name.lowercased()
    }
}

import CoreGraphics
import ImageIO

extension HardPicture {
    /// Compare a small patch in window coordinates. A caret or a few noisy pixels can change.
    func matches(_ other: HardPicture, around point: ScreenPoint) -> Bool {
        guard frame == other.frame, width == other.width, height == other.height,
              frame.width > 0, frame.height > 0 else { return false }
        let x = (point.x - frame.x) * Double(width) / frame.width
        let y = (point.y - frame.y) * Double(height) / frame.height
        let rect = CGRect(x: x - 16, y: y - 16, width: 32, height: 32).integral
            .intersection(CGRect(x: 0, y: 0, width: width, height: height))
        func patch(_ jpeg: Data) -> [UInt8]? {
            guard !rect.isEmpty, let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil)?.cropping(to: rect),
                  let context = CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 16,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
                  let bytes = context.data else { return nil }
            context.draw(image, in: CGRect(x: 0, y: 0, width: 16, height: 16))
            return Array(UnsafeBufferPointer(start: bytes.assumingMemoryBound(to: UInt8.self), count: 256))
        }
        guard let a = patch(jpeg), let b = patch(other.jpeg) else { return false }
        return zip(a, b).filter { abs(Int($0.0) - Int($0.1)) > 25 }.count <= 16
    }
}
