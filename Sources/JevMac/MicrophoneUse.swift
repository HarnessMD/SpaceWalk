import AppKit
import CoreAudio
import Darwin

/// Whether another app has the microphone open (a call, a recording), from macOS's own list of audio processes.
/// It opens nothing and hears nothing. When macOS doesn't answer, the answer is yes: better to pause than to
/// listen in on a call.
public enum MicrophoneUse {
    /// Parts of macOS that may hold the microphone all day (Siri, sound recognition). They are not a conversation.
    private static let system: Set<String> = [
        "com.apple.CoreSpeech", "com.apple.assistantd", "com.apple.SiriNCService", "com.apple.Siri",
        "com.apple.accessibility.heard", "com.apple.universalaccessd", "com.apple.audiomxd", "systemsoundserverd",
    ]

    /// The app that has it. The name is missing when macOS gives none, or when it could not say who has it.
    public struct App: Equatable, Sendable { public let name: String? }

    public static func byAnotherApp() -> App? {
        guard let processes = processes() else { return App(name: nil) }
        return processes.first { takesInput($0) && isAnotherApp($0) }.map { App(name: name($0)) }
    }

    static func outputBundles() -> [String] {
        (processes() ?? []).compactMap {
            number($0, kAudioProcessPropertyIsRunningOutput) == 1 ? bundleId($0) : nil
        }
    }

    private static func processes() -> [AudioObjectID]? {
        var address = property(kAudioHardwarePropertyProcessObjectList), size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return nil }
        var processes = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &processes) == noErr else { return nil }
        // The size is asked first, so the list can have shrunk since.
        return Array(processes.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    /// A browser or a call app often takes sound in a helper process: then the app it belongs to.
    private static func name(_ process: AudioObjectID) -> String? {
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        if let pid = number(process, kAudioProcessPropertyPID), let app = apps.first(where: { UInt32(bitPattern: $0.processIdentifier) == pid }) { return app.localizedName }
        guard let id = bundleId(process) else { return nil }
        return apps.first { $0.bundleIdentifier.map { id == $0 || id.hasPrefix($0 + ".") } ?? false }?.localizedName
    }

    private static func takesInput(_ process: AudioObjectID) -> Bool {
        var address = property(kAudioProcessPropertyIsRunningInput), value: UInt32 = 0, size = UInt32(MemoryLayout<UInt32>.size)
        switch AudioObjectGetPropertyData(process, &address, 0, nil, &size, &value) {
        case noErr: return value != 0
        case OSStatus(kAudioHardwareBadObjectError): return false   // it has quit since the list was read
        default: return true
        }
    }

    private static func isAnotherApp(_ process: AudioObjectID) -> Bool {
        if let pid = number(process, kAudioProcessPropertyPID), pid == UInt32(bitPattern: getpid()) { return false }
        return !system.contains(bundleId(process) ?? "")
    }

    private static func number(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var address = property(selector), value: UInt32 = 0, size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func bundleId(_ object: AudioObjectID) -> String? {
        var address = property(kAudioProcessPropertyBundleID), value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    private static func property(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        .init(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }
}
