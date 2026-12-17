import AppKit
import Carbon.HIToolbox
import Foundation
import os

/// Single source of truth for SpaceWalk's global push-to-talk shortcut (`display` for visual UI,
/// `spoken` for VoiceOver / accessibility labels, and Carbon + AppKit key codes for registration).
///
/// Control+Fn uses modifier changes. Other shortcuts use the Carbon registration.
public struct PushToTalkShortcut: Sendable, Equatable, Hashable, Codable {
    public static let defaultSpec = "ctrl+fn"
    public var isControlFn: Bool { spec == "ctrl+fn" }
    public static let defaultsKey = "pushToTalkShortcut"
    public static let defaultShortcut: PushToTalkShortcut = parse(defaultSpec)!

    /// Non-clashing alternatives offered when the user's shortcut collides with an enabled macOS
    /// system shortcut or when selecting another key (`ctrl+alt+j` and `⌃⌥Space` excluded).
    public static let presets: [PushToTalkShortcut] = [
        defaultShortcut,
        parse("ctrl+shift+space")!,
        parse("opt+shift+space")!,
        parse("ctrl+opt+shift+space")!,
        parse("ctrl+shift+m")!,
    ]

    /// Shortcuts already reserved by SpaceWalk or its CLI (`⌃⌥J`, `⌃⌥Space`, `⌃⌥⌘.`).
    public static let reservedSpecs: Set<String> = [
        "ctrl+opt+j",
        "ctrl+opt+space",
        "ctrl+opt+cmd+.",
    ]

    /// Canonical normalized spec (e.g. `"ctrl+shift+space"`).
    public let spec: String
    public let carbonModifiers: UInt32
    public let cocoaFlagsRawValue: UInt
    public let keyCode: UInt32
    /// Visual glyph representation (e.g. `"⌃⇧Space"`).
    public let display: String
    /// Spoken accessibility representation (e.g. `"Control Shift Space"`).
    public let spoken: String

    public var flags: NSEvent.ModifierFlags {
        NSEvent.ModifierFlags(rawValue: cocoaFlagsRawValue)
    }

    public var isReservedBySpaceWalk: Bool {
        Self.reservedSpecs.contains(spec)
    }

    public static func parse(_ rawSpec: String) -> PushToTalkShortcut? {
        let parts = rawSpec
            .lowercased()
            .split(separator: "+")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard parts.count >= 2, let keyName = parts.last else { return nil }

        if parts == ["ctrl", "fn"] || parts == ["control", "fn"] {
            return PushToTalkShortcut(spec: "ctrl+fn", carbonModifiers: UInt32(controlKey),
                                      cocoaFlagsRawValue: NSEvent.ModifierFlags([.control, .function]).rawValue,
                                      keyCode: UInt32(kVK_Function), display: "⌃Fn", spoken: "Control Fn")
        }
        var hasCtrl = false
        var hasOpt = false
        var hasShift = false
        var hasCmd = false

        for m in parts.dropLast() {
            switch m {
            case "ctrl", "control", "⌃": hasCtrl = true
            case "alt", "opt", "option", "⌥": hasOpt = true
            case "shift", "⇧": hasShift = true
            case "cmd", "command", "⌘": hasCmd = true
            default: return nil
            }
        }

        var mods: UInt32 = 0
        var flags: NSEvent.ModifierFlags = []
        var glyphs = ""
        var spokenWords: [String] = []
        var specParts: [String] = []

        if hasCtrl {
            mods |= UInt32(controlKey)
            flags.insert(.control)
            glyphs += "⌃"
            spokenWords.append("Control")
            specParts.append("ctrl")
        }
        if hasOpt {
            mods |= UInt32(optionKey)
            flags.insert(.option)
            glyphs += "⌥"
            spokenWords.append("Option")
            specParts.append("opt")
        }
        if hasShift {
            mods |= UInt32(shiftKey)
            flags.insert(.shift)
            glyphs += "⇧"
            spokenWords.append("Shift")
            specParts.append("shift")
        }
        if hasCmd {
            mods |= UInt32(cmdKey)
            flags.insert(.command)
            glyphs += "⌘"
            spokenWords.append("Command")
            specParts.append("cmd")
        }
        guard mods != 0 else { return nil }

        guard let resolved = resolveKey(keyName) else { return nil }
        specParts.append(resolved.canonicalToken)
        spokenWords.append(resolved.spokenKey)

        return PushToTalkShortcut(
            spec: specParts.joined(separator: "+"),
            carbonModifiers: mods,
            cocoaFlagsRawValue: flags.rawValue,
            keyCode: UInt32(resolved.keyCode),
            display: glyphs + resolved.displayKey,
            spoken: spokenWords.joined(separator: " ")
        )
    }

    private struct ResolvedKey {
        let keyCode: Int
        let canonicalToken: String
        let displayKey: String
        let spokenKey: String
    }

    private static func resolveKey(_ keyName: String) -> ResolvedKey? {
        let namedKeys: [String: (code: Int, canonical: String, display: String, spoken: String)] = [
            "space": (kVK_Space, "space", "Space", "Space"),
            "return": (kVK_Return, "return", "Return", "Return"),
            "enter": (kVK_Return, "return", "Return", "Return"),
            "escape": (kVK_Escape, "escape", "Esc", "Escape"),
            "esc": (kVK_Escape, "escape", "Esc", "Escape"),
            "tab": (kVK_Tab, "tab", "Tab", "Tab"),
            "f1": (kVK_F1, "f1", "F1", "F1"),
            "f2": (kVK_F2, "f2", "F2", "F2"),
            "f3": (kVK_F3, "f3", "F3", "F3"),
            "f4": (kVK_F4, "f4", "F4", "F4"),
            "f5": (kVK_F5, "f5", "F5", "F5"),
            "f6": (kVK_F6, "f6", "F6", "F6"),
            "f7": (kVK_F7, "f7", "F7", "F7"),
            "f8": (kVK_F8, "f8", "F8", "F8"),
            "f9": (kVK_F9, "f9", "F9", "F9"),
            "f10": (kVK_F10, "f10", "F10", "F10"),
            "f11": (kVK_F11, "f11", "F11", "F11"),
            "f12": (kVK_F12, "f12", "F12", "F12"),
        ]
        if let hit = namedKeys[keyName] {
            return ResolvedKey(
                keyCode: hit.code,
                canonicalToken: hit.canonical,
                displayKey: hit.display,
                spokenKey: hit.spoken
            )
        }

        // kVK_ANSI_* order from CarbonEvents.h (0x00 .. 0x2F).
        let ansiOrder = "asdfhgzxcv§bqweryt123465=97-80]ou[ip\u{0D}lj'k;\\,/nm."
        if keyName.count == 1, let ch = keyName.first, let idx = ansiOrder.firstIndex(of: ch), ch != "\u{0D}" {
            let code = ansiOrder.distance(from: ansiOrder.startIndex, to: idx)
            let upper = String(ch).uppercased()
            let spokenChar: String = switch ch {
            case ".": "Period"
            case ",": "Comma"
            case "/": "Slash"
            case ";": "Semicolon"
            case "'": "Apostrophe"
            case "-": "Minus"
            case "=": "Equals"
            case "[": "Left Bracket"
            case "]": "Right Bracket"
            case "\\": "Backslash"
            default: upper
            }
            return ResolvedKey(
                keyCode: code,
                canonicalToken: String(ch),
                displayKey: upper,
                spokenKey: spokenChar
            )
        }
        return nil
    }
}

// MARK: - Persistence seam

public protocol PushToTalkShortcutStoring: Sendable {
    func loadShortcut() -> PushToTalkShortcut?
    func saveShortcut(_ shortcut: PushToTalkShortcut)
}

public struct UserDefaultsPushToTalkShortcutStore: PushToTalkShortcutStoring {
    public let key: String

    public init(key: String = PushToTalkShortcut.defaultsKey) {
        self.key = key
    }

    public func loadShortcut() -> PushToTalkShortcut? {
        guard let spec = UserDefaults.standard.string(forKey: key) else { return nil }
        return PushToTalkShortcut.parse(spec)
    }

    public func saveShortcut(_ shortcut: PushToTalkShortcut) {
        UserDefaults.standard.set(shortcut.spec, forKey: key)
    }
}

public final class InMemoryPushToTalkShortcutStore: PushToTalkShortcutStoring, Sendable {
    private let state: OSAllocatedUnfairLock<PushToTalkShortcut?>

    public init(initial: PushToTalkShortcut? = nil) {
        self.state = OSAllocatedUnfairLock(initialState: initial)
    }

    public func loadShortcut() -> PushToTalkShortcut? {
        state.withLock { $0 }
    }

    public func saveShortcut(_ shortcut: PushToTalkShortcut) {
        state.withLock { $0 = shortcut }
    }
}

// MARK: - System shortcut clash detection

public struct SystemShortcutEntry: Sendable, Equatable {
    public var keyCode: UInt32
    public var carbonModifiers: UInt32
    public var enabled: Bool
    public var featureName: String?

    public init(keyCode: UInt32, carbonModifiers: UInt32, enabled: Bool, featureName: String? = nil) {
        self.keyCode = keyCode
        self.carbonModifiers = carbonModifiers
        self.enabled = enabled
        self.featureName = featureName
    }
}

public struct PushToTalkShortcutClash: Sendable, Equatable {
    public var shortcut: PushToTalkShortcut
    public var featureName: String?
    /// Plain user-facing sentence naming the conflict and inviting the user to pick another key.
    public var sentence: String
    /// Non-clashing alternative shortcuts ready to select in one click.
    public var alternatives: [PushToTalkShortcut]

    public init(
        shortcut: PushToTalkShortcut,
        featureName: String? = nil,
        sentence: String,
        alternatives: [PushToTalkShortcut]
    ) {
        self.shortcut = shortcut
        self.featureName = featureName
        self.sentence = sentence
        self.alternatives = alternatives
    }
}

public enum SystemShortcutClashDetector {
    public static let relevantCarbonModifierMask = UInt32(controlKey | optionKey | shiftKey | cmdKey)

    /// Converts Cocoa `NSEvent.ModifierFlags` bits (as stored in `com.apple.symbolichotkeys`) into
    /// Carbon modifier flags (`controlKey`, `optionKey`, `shiftKey`, `cmdKey`).
    public static func cocoaModifiersToCarbon(_ cocoaRaw: Int) -> UInt32 {
        let flags = NSEvent.ModifierFlags(rawValue: UInt(bitPattern: cocoaRaw))
        var out: UInt32 = 0
        if flags.contains(.control) { out |= UInt32(controlKey) }
        if flags.contains(.option) { out |= UInt32(optionKey) }
        if flags.contains(.shift) { out |= UInt32(shiftKey) }
        if flags.contains(.command) { out |= UInt32(cmdKey) }
        return out
    }

    public static func knownFeatureName(forSymbolicID id: String) -> String? {
        switch id {
        case "60": "switching input sources"
        case "61": "selecting the next input source"
        case "64": "Spotlight"
        case "65": "Finder search"
        case "28", "29", "30", "31", "184": "taking screenshots"
        case "32", "33", "36": "Mission Control"
        case "160": "Launchpad"
        case "175": "Dictation"
        case "190": "Quick Note"
        default: nil
        }
    }

    /// Parses `AppleSymbolicHotKeys` from `~/Library/Preferences/com.apple.symbolichotkeys.plist`.
    public static func parseSymbolicHotKeysDictionary(_ appleSymbolicHotKeys: [String: Any]) -> [SystemShortcutEntry] {
        var entries: [SystemShortcutEntry] = []
        for (id, rawEntry) in appleSymbolicHotKeys {
            guard let dict = rawEntry as? [String: Any] else { continue }
            let enabled = (dict["enabled"] as? Bool) ?? ((dict["enabled"] as? NSNumber)?.boolValue ?? false)
            guard let value = dict["value"] as? [String: Any],
                  (value["type"] as? String) == "standard",
                  let params = value["parameters"] as? [Any],
                  params.count >= 3,
                  let keyCode = (params[1] as? NSNumber)?.intValue,
                  let cocoaMods = (params[2] as? NSNumber)?.intValue,
                  keyCode >= 0, keyCode < 65535 else {
                continue
            }
            entries.append(SystemShortcutEntry(
                keyCode: UInt32(keyCode),
                carbonModifiers: cocoaModifiersToCarbon(cocoaMods),
                enabled: enabled,
                featureName: knownFeatureName(forSymbolicID: id)
            ))
        }
        return entries
    }

    /// Reads the user's currently enabled macOS system keyboard shortcuts on `@MainActor`
    /// (combining Carbon's `CopySymbolicHotKeys` with named entries from `com.apple.symbolichotkeys`).
    @MainActor
    public static func readEnabledSystemShortcuts() -> [SystemShortcutEntry] {
        var byCombo: [String: SystemShortcutEntry] = [:]

        if let suite = UserDefaults(suiteName: "com.apple.symbolichotkeys"),
           let dict = suite.dictionary(forKey: "AppleSymbolicHotKeys") {
            for entry in parseSymbolicHotKeysDictionary(dict) where entry.enabled {
                let k = "\(entry.keyCode):\(entry.carbonModifiers & relevantCarbonModifierMask)"
                byCombo[k] = entry
            }
        }

        var rawArray: Unmanaged<CFArray>?
        if CopySymbolicHotKeys(&rawArray) == noErr,
           let array = rawArray?.takeRetainedValue() as? [[String: Any]] {
            let codeKey = kHISymbolicHotKeyCode as String
            let modsKey = kHISymbolicHotKeyModifiers as String
            let enabledKey = kHISymbolicHotKeyEnabled as String
            for item in array {
                let enabled = (item[enabledKey] as? Bool) ?? ((item[enabledKey] as? NSNumber)?.boolValue ?? false)
                guard enabled,
                      let keyCode = (item[codeKey] as? NSNumber)?.intValue,
                      let carbonMods = (item[modsKey] as? NSNumber)?.intValue,
                      keyCode >= 0, keyCode < 65535 else {
                    continue
                }
                let maskedMods = UInt32(carbonMods) & relevantCarbonModifierMask
                let k = "\(keyCode):\(maskedMods)"
                if byCombo[k] == nil {
                    byCombo[k] = SystemShortcutEntry(
                        keyCode: UInt32(keyCode),
                        carbonModifiers: maskedMods,
                        enabled: true,
                        featureName: nil
                    )
                }
            }
        }

        return Array(byCombo.values)
    }

    public static func nonClashingAlternatives(
        excluding current: PushToTalkShortcut,
        enabledShortcuts: [SystemShortcutEntry]
    ) -> [PushToTalkShortcut] {
        PushToTalkShortcut.presets.filter { candidate in
            guard candidate != current, !candidate.isReservedBySpaceWalk else { return false }
            let maskedCandidate = candidate.carbonModifiers & relevantCarbonModifierMask
            return !enabledShortcuts.contains { entry in
                entry.enabled
                    && entry.keyCode == candidate.keyCode
                    && (entry.carbonModifiers & relevantCarbonModifierMask) == maskedCandidate
            }
        }
    }

    public static func detectClash(
        for shortcut: PushToTalkShortcut,
        enabledShortcuts: [SystemShortcutEntry],
        registrationConflict: Bool = false
    ) -> PushToTalkShortcutClash? {
        let alternatives = nonClashingAlternatives(excluding: shortcut, enabledShortcuts: enabledShortcuts)

        if shortcut.isReservedBySpaceWalk {
            return PushToTalkShortcutClash(
                shortcut: shortcut,
                featureName: "SpaceWalk",
                sentence: "\(shortcut.display) is already reserved by SpaceWalk. Pick another push-to-talk key.",
                alternatives: alternatives
            )
        }

        let masked = shortcut.carbonModifiers & relevantCarbonModifierMask
        if let match = enabledShortcuts.first(where: {
            $0.enabled
                && $0.keyCode == shortcut.keyCode
                && ($0.carbonModifiers & relevantCarbonModifierMask) == masked
        }) {
            let sentence: String
            if let feature = match.featureName, !feature.isEmpty {
                sentence = "\(shortcut.display) is already turned on in macOS for \(feature). Pick another push-to-talk key so pressing it doesn't trigger macOS."
            } else {
                sentence = "\(shortcut.display) is already used by an enabled macOS keyboard shortcut. Pick another push-to-talk key so pressing it doesn't trigger macOS."
            }
            return PushToTalkShortcutClash(
                shortcut: shortcut,
                featureName: match.featureName,
                sentence: sentence,
                alternatives: alternatives
            )
        }

        if registrationConflict {
            return PushToTalkShortcutClash(
                shortcut: shortcut,
                featureName: nil,
                sentence: "\(shortcut.display) is already in use by macOS or another open app. Pick another push-to-talk key.",
                alternatives: alternatives
            )
        }

        return nil
    }
}
