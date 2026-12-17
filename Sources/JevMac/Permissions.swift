import ApplicationServices
import AVFoundation
import Foundation
import Speech

public enum PermissionState: String, Sendable {
    case authorized, denied, restricted, notDetermined, unknown
}

/// Specific permission or audio-startup failure surfaced in plain language when push-to-talk cannot open.
public enum PushToTalkPermissionError: Error, Sendable, Equatable {
    case microphoneDenied
    case speechRecognitionDenied
    case audioStartupFailed

    public var sentence: String {
        switch self {
        case .microphoneDenied:
            return "SpaceWalk can't hear you because Microphone access is off. Turn on Microphone for SpaceWalk in System Settings > Privacy & Security > Microphone."
        case .speechRecognitionDenied:
            return "SpaceWalk can't transcribe speech because Speech Recognition is off. Turn on Speech Recognition for SpaceWalk in System Settings > Privacy & Security > Speech Recognition."
        case .audioStartupFailed:
            return "SpaceWalk couldn't start the microphone. Check Microphone and Speech Recognition for SpaceWalk in System Settings > Privacy & Security."
        }
    }
}

/// The grants the app needs: Microphone, Speech Recognition, Accessibility, Input Monitoring, and
/// Screen Recording for screen capture. Each is asked for from its own button in onboarding (`PermissionGate`).
public enum Permissions {
    public static func microphone() -> PermissionState {
        map(AVCaptureDevice.authorizationStatus(for: .audio))
    }

    public static func requestMicrophone() async -> PermissionState {
        if microphone() == .authorized { return .authorized }
        let ok = await AVCaptureDevice.requestAccess(for: .audio)
        return ok ? .authorized : microphone()
    }

    public static func speech() -> PermissionState {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: .authorized
        case .denied: .denied
        case .restricted: .restricted
        case .notDetermined: .notDetermined
        @unknown default: .unknown
        }
    }

    public static func requestSpeech() async -> PermissionState {
        if speech() == .authorized { return .authorized }
        return await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { _ in cont.resume(returning: speech()) }
        }
    }

    /// Listen-only global keyboard monitoring (`NSEvent.addGlobalMonitorForEvents`, `CGEvent.tapCreate`,
    /// `CGEventSource.keyState`). Satisfied by Input Monitoring or Accessibility trust on macOS.
    public static func inputMonitoring() -> PermissionState {
        (CGPreflightListenEventAccess() || AXIsProcessTrusted()) ? .authorized : .denied
    }

    /// Registers the app under System Settings > Privacy & Security > Input Monitoring and prompts once.
    @discardableResult
    public static func requestInputMonitoring() -> PermissionState {
        if inputMonitoring() == .authorized { return .authorized }
        return CGRequestListenEventAccess() ? .authorized : inputMonitoring()
    }

    /// Accessibility trust for this process (AX reads and synthetic input). With `prompt`,
    /// macOS shows the System Settings prompt once.
    public static func accessibility(prompt: Bool = false) -> PermissionState {
        if prompt {
            let opts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary   // kAXTrustedCheckOptionPrompt
            return AXIsProcessTrustedWithOptions(opts) ? .authorized : .denied
        }
        return AXIsProcessTrusted() ? .authorized : .denied
    }

    public static func screenRecording() -> PermissionState { CGPreflightScreenCaptureAccess() ? .authorized : .denied }

    /// Adds SpaceWalk to the Screen Recording list and shows macOS's dialog once.
    public static func requestScreenRecording() { _ = CGRequestScreenCaptureAccess() }

    private static func map(_ s: AVAuthorizationStatus) -> PermissionState {
        switch s {
        case .authorized: .authorized
        case .denied: .denied
        case .restricted: .restricted
        case .notDetermined: .notDetermined
        @unknown default: .unknown
        }
    }
}
