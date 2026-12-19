import AppKit
import Foundation
import JevCore
import JevMac

/// The menu bar carries no transcript. All text and controls sit below the camera.
@MainActor
final class NotchWindow: NSObject, OverlayRenderer {
    private let answer = NotchAnswer()
    private var preview = false
    private let panel = PassiveNotchPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
    private let shape = NotchShapeView()
    private let line = NSTextField(labelWithString: "")
    private let meter = LevelMeterView()
    private let mark = NSView()
    private let second = NSView()
    private let symbol = NSTextField(labelWithString: "")
    private let spinner = BrightSpinner()
    private var display: NSScreen?
    private var expanded = false
    var stopped = false { didSet { if oldValue != stopped { update() } } }
    var microphoneApp: String? { didSet { if oldValue != microphoneApp { update() } } }
    /// What the panel's request is doing now. Shown with Stop from its start to its end.
    var task: String? { didSet { if oldValue != task { if task != nil { heard = false }; update() } } }
    /// The request's plan as one short line ("1/3 ✓ New tab · ▸ Visit github.com · …"), shown in place of `task`.
    var checklist: String? { didSet { if oldValue != checklist { update() } } }
    /// The talk key came up after something was said, and the request has not started yet: the words it has
    /// so far, with the spinner. Set within a frame of the key, long before the words are final.
    var heard = false { didSet { if oldValue != heard { update() } } }
    private let button = NSButton()
    private let modeButton = NSButton()
    weak var handsFree: HandsFree? { didSet { updateMode() } }

    func updateMode() { update() }

    @objc private func chooseMode() {
        guard let handsFree else { return }
        let menu = NSMenu()
        for mode in HandsFree.Mode.allCases {
            let item = menu.addItem(withTitle: mode.rawValue, action: #selector(selectMode(_:)), keyEquivalent: "")
            item.target = self
            item.state = mode == handsFree.mode ? .on : .off
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: modeButton.bounds.height), in: modeButton)
    }

    @objc private func selectMode(_ item: NSMenuItem) {
        guard let handsFree, let mode = HandsFree.Mode(rawValue: item.title) else { return }
        Task {
            UserDefaults.standard.set(mode == .off, forKey: RunUI.holdToTalkKey)
            await handsFree.select(mode)
        }
    }
    private var model = OverlayModel()
    private var enabled = false
    private var hovering = false
    private var hoverStart: TimeInterval?
    private var hint: String?
    private var timer: Timer?
    private var fold: Task<Void, Never>?
    private var resultFold: Task<Void, Never>?
    private var transient: String?
    /// Set while `transient` says how the panel's request ended: whether it was done.
    private var done: Bool?
    private var previous: String?
    private var lastFrame: NSRect?
    private var pauseExpanded = false
    private var action: (() -> Void)?
    var hoverHint: (() -> String?)?
    var trace: ((String, [String: JSONValue]) -> Void)?
    var onClick: (() -> Void)? { didSet { shape.onClick = onClick } }
    var onMute: (() -> Void)?
    var onStop: (() -> Void)?
    var pauseReason: String? {
        didSet {
            guard oldValue != pauseReason else { return }
            pauseExpanded = pauseReason != nil
            transient = nil
            fold?.cancel()
            if pauseExpanded { scheduleFold(seconds: 3) }
            update()
        }
    }
    var callPaused = false { didSet { if oldValue != callPaused { update() } } }
    var debugPanel: NSPanel { panel }
    var isVisible: Bool { enabled }

    override init() {
        super.init()
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
        panel.isOpaque = false
        shape.addSubview(answer)
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        // The microphone indicator remains visible even over full-screen apps.
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = shape
        for child in [mark, second, line, meter, symbol, spinner, button, modeButton] { shape.addSubview(child) }
        for bar in [mark, second] {
            bar.wantsLayer = true
            bar.layer?.cornerRadius = 1
        }
        symbol.font = .systemFont(ofSize: 13, weight: .bold)
        line.font = .systemFont(ofSize: 13, weight: .medium)
        line.textColor = .white
        line.maximumNumberOfLines = 1
        modeButton.toolTip = "Control+Fn+Space toggles Always on"
        modeButton.target = self
        modeButton.action = #selector(chooseMode)
        modeButton.isBordered = false
        modeButton.font = .systemFont(ofSize: 12, weight: .medium)
        modeButton.imagePosition = .imageLeading
        button.target = self
        button.action = #selector(performAction)
        button.isBordered = false
        button.font = .systemFont(ofSize: 13, weight: .semibold)
        NotificationCenter.default.addObserver(self, selector: #selector(screenChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    @objc private func performAction() { action?() }
    @objc private func screenChanged() { display = nil; update(animated: false) }

    func show() {
        enabled = true
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.pollHover() }
            }
        }
        update(animated: false)
    }

    func hide() {
        enabled = false
        display = nil
        expanded = false
        timer?.invalidate()
        timer = nil
        hoverStart = nil
        hovering = false
        panel.orderOut(nil)
    }

    private func pollHover() {
        guard panel.isVisible, panel.frame.contains(NSEvent.mouseLocation) else {
            hoverStart = nil
            if hovering { hovering = false; hint = nil; update() }
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        guard let hoverStart else { self.hoverStart = now; return }
        if !hovering, now - hoverStart >= 0.15 {
            hovering = true
            hint = hoverHint?()
            update()
        }
    }

    private func scheduleFold(seconds: Double) {
        fold?.cancel()
        fold = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            self?.transient = nil
            self?.pauseExpanded = false
            self?.update()
        }
    }

    func render(_ m: OverlayModel) {
        model = m
        let completed = m.chips.last.flatMap { $0.state == .running ? nil : $0.label }
        let status = m.statusLine.isEmpty ? nil : OverlayText.compactEvidence(m.statusLine)
        let result = m.notice ?? m.help?.first ?? completed ?? status
        if resultFold != nil || answer.hasAnswer { previous = result; update(); return }
        if m.paused || (!m.engaged && !m.rawText.isEmpty && m.chips.isEmpty && m.notice == nil && m.help == nil) {
            transient = nil
        } else if let result, result != previous, pauseReason == nil || m.notice != nil {
            transient = result
            done = nil
            scheduleFold(seconds: result == "Say SpaceWalk first" ? 2 : 1.8)
        }
        previous = result
        update()
    }

    private func scheduleResultFold(seconds: Double) {
        resultFold?.cancel()
        resultFold = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(seconds))
                while let panel = self?.panel, panel.isVisible, panel.frame.contains(NSEvent.mouseLocation) {
                    try await Task.sleep(for: .milliseconds(100))
                }
            } catch { return }
            self?.beginRequest()
        }
    }

    func beginRequest() {
        resultFold?.cancel()
        resultFold = nil
        fold?.cancel()
        transient = nil
        done = nil
        answer.reset()
        update()
    }

    func stream(_ text: String, _ labels: [String], _ completed: Int) {
        fold?.cancel()
        resultFold?.cancel()
        resultFold = nil
        answer.stream(text, labels, completed)
        update(animated: false)
    }

    func showPlan(_ plan: PlanChecklist) {
        answer.plan(plan)
        update()
    }

    func control(_ words: String, copy: (String) -> Bool = { text in
        let board = NSPasteboard.general
        board.clearContents()
        return board.setString(text, forType: .string)
    }) -> Bool {
        guard enabled, pauseReason == nil, model.pending == nil, handsFree?.sleeping != true,
              answer.control(words, dryRun: model.dryRun, copy: copy) else { return false }
        heard = false
        if !answer.hasAnswer {
            resultFold?.cancel()
            resultFold = nil
            transient = nil
            previous = model.notice
        } else if resultFold != nil {
            scheduleResultFold(seconds: answer.readingTime)
        }
        update(animated: false)
        return true
    }

    func finish(_ notice: String?, unverified: Bool) {
        heard = false
        fold?.cancel()
        let message = (notice ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var detail = message
        done = nil
        if message == "Stopped" || message == "Stopped." {
            answer.reset()
            transient = "Stopped"
            detail = ""
            done = false
        } else if message.hasPrefix("Failed:") {
            transient = "Failed"
            detail = String(message.dropFirst("Failed:".count)).trimmingCharacters(in: .whitespaces)
            done = false
        } else if unverified || message.hasPrefix("Not checked") || message.hasPrefix("Done, not checked") {
            transient = "Not checked"
            for prefix in ["Done, not checked", "Not checked"] where message.hasPrefix(prefix) {
                let suffix = message.dropFirst(prefix.count)
                detail = String(suffix.drop(while: { ".: ".contains($0) }))
            }
        } else if message.isEmpty {
            transient = "Done"
            done = true
        } else {
            transient = message.hasPrefix("Dry run") ? "Dry run" : answer.hasAnswer ? "Answer" : "Notice"
        }
        answer.finish(detail)
        scheduleResultFold(seconds: answer.hasAnswer ? answer.readingTime : done == true ? 1.8 : 8)
        update()
    }

    func previewOffscreen() {
        preview = true
        enabled = true
        update(animated: false)
    }

    private func update(animated: Bool = true) {
        guard enabled else { return }
        var text: String?
        var label = ""
        var hearing = false
        let muted = !model.listening && model.armed == nil && transient == nil
        var off = false
        var glyph = ""
        var color: NSColor = .systemYellow
        var busy = false
        action = nil
        if handsFree?.sleeping == true && model.listening {
            text = "Asleep. Say “SpaceWalk, wake up”"
        } else if model.pending != nil {
            text = "Waiting for your Yes"
            glyph = "●"
            color = .systemOrange
            label = "Show"
            action = onClick
        } else if let notice = model.notice, transient == notice, task == nil, resultFold == nil, !answer.hasAnswer {
            text = notice
        } else if let pauseReason {
            if pauseExpanded || hovering {
                glyph = "Ⅱ"
                text = pauseReason

            }
        } else if let step = model.chips.last(where: { $0.state == .running }) {
            text = step.label
            label = "Stop"
            action = onStop
        } else if let task {
            text = task
            label = "Stop"
            action = onStop
        } else if answer.hasAnswer && model.engaged && !model.rawText.isEmpty && model.rawText != model.consumed && model.micLoud {
            hearing = true
            text = model.rawText
        } else if answer.hasAnswer || (resultFold != nil && answer.hasContent) {
            text = transient ?? "Answer"
            if done == true { glyph = "✓"; color = .systemGreen }
            if done == false { glyph = "!" }
            label = "Close"
            action = { [weak self] in
                guard let self else { return }
                if answer.hasAnswer { _ = control("close") }
                else { beginRequest() }
            }
        } else if heard {
            hearing = !model.rawText.isEmpty   // the newest words stay in view
            text = model.rawText.isEmpty ? "Got it" : model.rawText
            busy = true
        } else if model.badgeCount > 0 {
            text = "Say a number from 1 to \(model.badgeCount)"
        } else if callPaused && model.listening && transient == nil && model.rawText.isEmpty {
            text = "Say SpaceWalk first · " + (microphoneApp ?? "Another app") + " is using the mic"
        } else if muted {
            off = !hovering
            if hovering {
                text = model.holdToTalk ? "Hold \(model.hotKey) to talk" : "Not listening. Click to open"
            }
        } else if model.offline != nil && model.engaged {
            text = "Can’t reach Jev"
        } else if let armed = model.armed {
            text = armed
        } else if model.engaged && !model.rawText.isEmpty && model.rawText != model.consumed && model.chips.isEmpty {
            hearing = true
            text = model.rawText
        } else {
            if transient != nil, done == false {
                glyph = "!"
            } else if transient != nil, done == true || (model.chips.last?.state == .verified && model.notice == nil) {
                glyph = "✓"
                color = .systemGreen
            }
            let prompt = stopped ? "Say “SpaceWalk” first." : hint ?? "Listening"
            text = transient ?? (hovering ? prompt : nil)
        }

        if hovering && model.listening && action == nil && pauseReason == nil && model.pending == nil {
            label = "Mute"
            action = onMute
        }
        #if AUDIO_FEED
        if Run.testAudio {
            off = false
            hearing = false
            text = text.map { "Test audio · " + $0 } ?? "Test audio"
        }
        #endif
        let mode = handsFree?.mode
        let watching = mode == .always
        let blocked = watching && handsFree?.screenPaused == true && handsFree?.sleeping != true
        let showMode = watching || (mode != nil && hovering)
        modeButton.isHidden = !showMode
        modeButton.title = (blocked ? "Paused" : mode?.rawValue ?? "") + " ▾"
        modeButton.contentTintColor = blocked ? .systemYellow : watching ? .systemGreen : .white
        modeButton.image = watching ? NSImage(systemSymbolName: blocked ? "eye.slash" : "eye", accessibilityDescription: "Always on") : nil
        modeButton.setAccessibilityLabel(blocked ? "Always on paused" : "Mode, " + (mode?.rawValue ?? ""))
        if mode != nil { off = false }
        let open = text != nil || showMode
        // Choose once per expansion. Mouse movement must not pull an open
        // action away from the display where the user first saw it.
        if open && !expanded { display = nil }
        expanded = open
        let screen = preview ? nil : display ?? NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? UserScreen.current
        guard preview || screen != nil else { return }
        let bounds = screen?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        display = screen
        let band: CGFloat = screen?.safeAreaInsets.top ?? 32
        if off && band == 0 { panel.orderOut(nil); return }
        let left = screen?.auxiliaryTopLeftArea?.width ?? 0
        let right = screen?.auxiliaryTopRightArea?.width ?? 0
        let resting: CGFloat = band == 0 ? 60 : (left > 0 && right > 0 ? bounds.width - left - right : 200)
        let paused = pauseReason != nil || callPaused
        // After a takeover it still listens for its name: yellow only when the microphone is off.
        let heard = model.listening
        let bar: NSColor = paused && !heard ? .systemYellow : .systemGreen
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        line.stringValue = text ?? ""
        line.lineBreakMode = hearing ? .byTruncatingHead : .byTruncatingTail   // the newest words, else the start
        line.isHidden = !open
        meter.isHidden = !hearing || busy
        meter.level = reduced ? 0.03 : model.level
        button.isHidden = action == nil
        let working = label == "Stop" || busy
        spinner.spinning = working && !reduced
        if working && reduced { glyph = "•"; color = .systemPurple }
        symbol.stringValue = glyph
        symbol.textColor = color
        symbol.isHidden = glyph.isEmpty
        button.title = label == "Stop" ? "■ Stop" : label
        button.setAccessibilityLabel(label == "Show" ? "Show confirmation" : label)
        button.contentTintColor = label == "Stop" ? NSColor(srgbRed: 1, green: 0.47, blue: 0.47, alpha: 1) : .white
        let modeWidth: CGFloat = showMode ? ceil(modeButton.intrinsicContentSize.width) + 12 : 0
        let actionWidth: CGFloat = action == nil ? 0 : max(48, button.intrinsicContentSize.width + 12)
        let trailing = actionWidth + modeWidth
        let leading: CGFloat = working || !glyph.isEmpty ? 34 : (hearing ? 40 : 14)
        let details = answer.hasContent && (label == "Stop" || label == "Close")
        answer.isHidden = !details
        let width = details ? min(420, bounds.width) : open ? max(resting, min(360, ceil(line.intrinsicContentSize.width) + leading + trailing + 14)) : resting
        let extra = details ? answer.fit(width: width) : 0
        answer.frame.origin = NSPoint(x: 0, y: band + 28)
        let height = band + (open ? 28 : off ? 0 : 6) + extra
        let frame = NSRect(x: bounds.midX - width / 2, y: bounds.maxY - height,
                           width: width, height: height)
        shape.flare = 0
        shape.bottomRadius = open ? 14 : (band > 0 ? 11 : 4)
        shape.outlined = open
        mark.isHidden = open || off || mode == .off
        second.isHidden = open || !paused
        mark.layer?.backgroundColor = bar.cgColor
        second.layer?.backgroundColor = bar.cgColor
        mark.frame = NSRect(x: width / 2 - 14, y: band + 2, width: paused ? 12 : 28, height: 2)
        second.frame = NSRect(x: width / 2 + 2, y: band + 2, width: 12, height: 2)
        symbol.frame = NSRect(x: 12, y: band + 5, width: 18, height: 18)
        spinner.frame = NSRect(x: 10, y: band + 6, width: 16, height: 16)
        meter.frame = NSRect(x: 12, y: band + 6, width: 20, height: 16)
        line.frame = NSRect(x: leading, y: band + 5, width: width - leading - trailing - 10, height: 18)
        button.frame = NSRect(x: width - trailing - 6, y: band, width: actionWidth, height: 28)
        modeButton.frame = NSRect(x: width - modeWidth - 6, y: band, width: modeWidth, height: 28)
        shape.setAccessibilityLabel(open ? (text ?? modeButton.title) : mode == .off ? "Off" : (off ? "Not listening" : paused ? (heard ? "Paused, still listening" : "Paused") : "Listening"))
        if frame != lastFrame || !animated {
            lastFrame = frame
            trace?("notch", ["expanded": .bool(open), "width": .number(Double(width))])
            if animated && !details && !reduced && panel.isVisible {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.16
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    panel.animator().setFrame(frame, display: true)
                }
            } else {
                panel.setFrame(frame, display: true)
            }
        }
        if !preview && !panel.isVisible { panel.orderFrontRegardless() }
    }
}

/// The black notch continuation: straight top edge (against the screen edge), concave "flare"
/// corners at the top that blend into the menu bar, rounded bottom corners.
final class NotchShapeView: NSView {
    var flare: CGFloat = 12 { didSet { needsLayout = true } }
    var bottomRadius: CGFloat = 22 { didSet { needsLayout = true } }
    private let fill = CAShapeLayer()
    var outlined = false { didSet { edge.isHidden = !outlined } }
    private let edge = CAShapeLayer()
    var onClick: (() -> Void)?

    override func mouseDown(with event: NSEvent) { onClick?() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        fill.fillColor = NSColor.black.cgColor
        edge.fillColor = nil
        edge.strokeColor = NSColor.white.withAlphaComponent(0.10).cgColor
        edge.lineWidth = 1
        layer?.addSublayer(fill)
        layer?.addSublayer(edge)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }   // y down: 0 is the screen's top edge

    override func layout() {
        super.layout()
        let w = bounds.width, h = bounds.height
        let r = min(bottomRadius, h / 2)
        let f = min(flare, w / 4)
        let path = CGMutablePath()
        // Top edge, full width (the flares eat into the outer corners).
        path.move(to: CGPoint(x: 0, y: 0))
        path.addLine(to: CGPoint(x: w, y: 0))
        // Right flare: concave quarter curve from the top edge down onto the body's right side.
        path.addQuadCurve(to: CGPoint(x: w - f, y: f), control: CGPoint(x: w - f, y: 0))
        path.addLine(to: CGPoint(x: w - f, y: h - r))
        path.addArc(tangent1End: CGPoint(x: w - f, y: h), tangent2End: CGPoint(x: w - f - r, y: h), radius: r)
        path.addLine(to: CGPoint(x: f + r, y: h))
        path.addArc(tangent1End: CGPoint(x: f, y: h), tangent2End: CGPoint(x: f, y: h - r), radius: r)
        path.addLine(to: CGPoint(x: f, y: f))
        path.addQuadCurve(to: CGPoint(x: 0, y: 0), control: CGPoint(x: f, y: 0))
        path.closeSubpath()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        fill.path = path
        // Hairline on the visible outline only (not the top edge, which meets the bezel).
        let outline = CGMutablePath()
        outline.move(to: CGPoint(x: w, y: 0))
        outline.addQuadCurve(to: CGPoint(x: w - f, y: f), control: CGPoint(x: w - f, y: 0))
        outline.addLine(to: CGPoint(x: w - f, y: h - r))
        outline.addArc(tangent1End: CGPoint(x: w - f, y: h), tangent2End: CGPoint(x: w - f - r, y: h), radius: r)
        outline.addLine(to: CGPoint(x: f + r, y: h))
        outline.addArc(tangent1End: CGPoint(x: f, y: h), tangent2End: CGPoint(x: f, y: h - r), radius: r)
        outline.addLine(to: CGPoint(x: f, y: f))
        outline.addQuadCurve(to: CGPoint(x: 0, y: 0), control: CGPoint(x: f, y: 0))
        edge.path = outline
        CATransaction.commit()
    }
}

/// Four bars that follow the microphone level.
final class LevelMeterView: NSView {
    var level: Float = 0 { didSet { needsLayout = true } }
    var tint: NSColor = .systemGreen { didSet { needsLayout = true } }
    private var bars: [CALayer] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        for _ in 0..<4 {
            let b = CALayer(); b.cornerRadius = 1.5; layer?.addSublayer(b); bars.append(b)
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let w = bounds.width, h = bounds.height
        let gap: CGFloat = 3
        let bw = (w - gap * CGFloat(bars.count - 1)) / CGFloat(bars.count)
        // Map RMS (~0.005 quiet, ~0.1 loud) to 0...1 on a log-ish curve; stagger the bars.
        let norm = CGFloat(min(1, max(0, (log10(Double(max(level, 0.0005))) + 3.3) / 2.3)))
        let weights: [CGFloat] = [0.55, 1.0, 0.8, 0.4]
        CATransaction.begin()
        CATransaction.setDisableActions(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        CATransaction.setAnimationDuration(0.08)
        for (i, b) in bars.enumerated() {
            let bh = max(3, h * min(1, norm * weights[i] + 0.12))
            b.frame = CGRect(x: CGFloat(i) * (bw + gap), y: (h - bh) / 2, width: bw, height: bh)
            b.backgroundColor = tint.withAlphaComponent(0.35 + 0.65 * norm).cgColor
        }
        CATransaction.commit()
    }
}

/// White on the black notch. The system's spinner is grey there and hard to see.
private final class BrightSpinner: NSView {
    private let arc = CAShapeLayer()

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 16, height: 16))
        wantsLayer = true
        isHidden = true
        arc.frame = bounds
        let path = CGMutablePath()
        path.addArc(center: CGPoint(x: 8, y: 8), radius: 6, startAngle: 0, endAngle: 1.5 * .pi, clockwise: false)
        arc.path = path
        arc.fillColor = nil
        arc.strokeColor = NSColor.white.cgColor
        arc.lineWidth = 2
        arc.lineCap = .round
        layer?.addSublayer(arc)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    var spinning = false {
        didSet {
            guard oldValue != spinning else { return }
            isHidden = !spinning
            guard spinning else { return arc.removeAllAnimations() }
            let turn = CABasicAnimation(keyPath: "transform.rotation.z")
            turn.fromValue = 0
            turn.toValue = -2 * Double.pi
            turn.duration = 0.9
            turn.repeatCount = .infinity
            turn.isRemovedOnCompletion = false
            arc.add(turn, forKey: "turn")
        }
    }
}
