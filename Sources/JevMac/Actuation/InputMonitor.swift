import AppKit
import CoreGraphics
import Foundation
import JevCore

/// Watches every mouse and keyboard event in the session through a listen-only event tap and
/// reports each as an `InputObservation`. It never changes or blocks an event. It needs the
/// Accessibility or Input Monitoring permission, which the user grants (never us).
public final class InputMonitor: @unchecked Sendable {
    public typealias Handler = @Sendable (InputObservation) -> Void
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var activation: NSObjectProtocol?
    private let handler: Handler

    public init(handler: @escaping Handler) { self.handler = handler }

    public static let watched: [CGEventType] = [
        .mouseMoved, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp,
        .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .keyDown, .keyUp, .flagsChanged, .scrollWheel,
    ]

    /// Starts the tap on the main run loop. False when the permission is missing.
    @discardableResult
    public func start() -> Bool {
        guard tap == nil else { return true }
        let mask = Self.watched.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        let me = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                          eventsOfInterest: mask, callback: { _, type, event, refcon in
            if let refcon {
                let monitor = Unmanaged<InputMonitor>.fromOpaque(refcon).takeUnretainedValue()
                monitor.receive(type, event)
            }
            return Unmanaged.passUnretained(event)
        }, userInfo: me) else { return false }
        self.tap = tap
        source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        // An app coming to the front (Cmd-Tab, a Dock click) is reported too: if it is the
        // agent's target app, the user's next keys go there (god's takeover rule).
        let handler = self.handler
        activation = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: nil) { note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            handler(InputObservation(.appActivated, targetPid: app?.processIdentifier))
        }
        return true
    }

    public func stop() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let activation { NSWorkspace.shared.notificationCenter.removeObserver(activation) }
        tap = nil; source = nil; activation = nil
    }

    private func receive(_ type: CGEventType, _ event: CGEvent) {
        // The system turns a slow tap off. Turn it back on: missing a takeover is not acceptable.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        }
        handler(CGEventFactory.observation(event, type: type, frontmostPid: NSWorkspace.shared.frontmostApplication?.processIdentifier))
    }

    deinit { stop() }
}
