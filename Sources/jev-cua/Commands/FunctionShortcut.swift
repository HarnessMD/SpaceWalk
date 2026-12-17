import AppKit
import Carbon.HIToolbox
import JevMac

/// Carbon hot keys need a non-modifier. Observe the actual Fn transition so arrow keys
/// (which also carry the function flag) can never start a hold. Claim only chorded Space.
@MainActor
final class FunctionShortcut {
    private weak var owner: Stopper?
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var fn = false, held = false, consumed = false, space = false
    private var pending: Task<Void, Never>?

    func install(_ owner: Stopper) -> Bool {
        guard tap == nil else { return true }
        self.owner = owner
        let mask = [CGEventType.flagsChanged, .keyDown, .keyUp].reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                           eventsOfInterest: mask, callback: { _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            let shortcut = Unmanaged<FunctionShortcut>.fromOpaque(context).takeUnretainedValue()
            let handled = MainActor.assumeIsolated { shortcut.receive(type, event) }
            return handled ? nil : Unmanaged.passUnretained(event)
        }, userInfo: context) else { return false }
        tap = port
        source = CFMachPortCreateRunLoopSource(nil, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        return true
    }

    func stop() {
        pending?.cancel()
        if let tap { CFMachPortInvalidate(tap) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil; source = nil
    }

    private func receive(_ type: CGEventType, _ event: CGEvent) -> Bool {
        guard let owner else { return false }
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            pending?.cancel()
            if held { Task { await owner.keyUp(source: "fn") } }
            held = false; fn = false; consumed = false; space = false
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        }
        guard !SpaceWalkEvent.isOurs(event) else { return false }
        let key = Int(event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags.intersection([.maskControl, .maskSecondaryFn, .maskCommand, .maskAlternate, .maskShift])
        if type == .flagsChanged {
            if key == kVK_Function { fn = flags.contains(.maskSecondaryFn) }
            if !fn || !flags.contains(.maskControl) {
                pending?.cancel()
                if held { Task { await owner.keyUp(source: "fn") } }
                held = false; consumed = false
            } else if flags != [.maskControl, .maskSecondaryFn] {
                cancelHold(owner)
            } else if !held && !consumed && owner.hotKey.isControlFn && owner.loop.isHoldToTalk && owner.handsFree?.isOn != true {
                held = true
                pending = Task {
                    // Let Space complete the toggle before opening the microphone.
                    try? await Task.sleep(for: .milliseconds(150))
                    guard !Task.isCancelled, owner.loop.isHoldToTalk, owner.hotKey.isControlFn else { return }
                    await owner.keyDown(source: "fn")
                }
            }
        }
        guard key == kVK_Space else {
            if type == .keyDown, fn, flags.contains(.maskControl) { cancelHold(owner) }
            return false
        }
        if space {
            if type == .keyUp { space = false }
            return true
        }
        guard type == .keyDown, fn, flags == [.maskControl, .maskSecondaryFn],
              event.getIntegerValueField(.keyboardEventAutorepeat) == 0,
              let mic = owner.handsFree, mic.perception != nil, !mic.shut, !mic.isAway else { return false }
        pending?.cancel()
        space = true; consumed = true; held = false
        Task { await owner.toggleAlwaysOn(mic) }
        return true
    }

    private func cancelHold(_ owner: Stopper) {
        pending?.cancel()
        consumed = true
        if held { owner.cancelFunctionHold() }
        held = false
    }
}
