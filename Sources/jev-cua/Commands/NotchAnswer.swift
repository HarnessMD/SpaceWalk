import AppKit
import JevCore
import JevMac

final class PassiveNotchPanel: NSPanel, PointerClickOverlay {
    private var clicks = 0
    private var wasIgnoring = false

    func beginPointerClick() {
        if clicks == 0 {
            wasIgnoring = ignoresMouseEvents
            ignoresMouseEvents = true
        }
        clicks += 1
    }

    func endPointerClick() {
        clicks -= 1
        if clicks == 0 { ignoresMouseEvents = wasIgnoring }
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Plain text only. Neither the document nor its scroll view edits or selects text.
@MainActor
final class NotchAnswer: NSView {
    private let scroll = NSScrollView()
    private let body = NSTextField(wrappingLabelWithString: "")
    private let hints = NSTextField(labelWithString: "")
    private let lineHeight = NSLayoutManager().defaultLineHeight(for: .systemFont(ofSize: 14))
    private var answer = ""
    private var closing = ""
    private var steps = ""
    private var copied: Bool?
    private var dismissed = false

    var hasAnswer: Bool { !answer.isEmpty && !dismissed }
    var hasContent: Bool { hasAnswer || !steps.isEmpty || !closing.isEmpty }
    var readingTime: Double {
        let words = (answer + " " + closing).split(whereSeparator: { $0.isWhitespace }).count
        return min(60, max(10, Double(words) / 3))
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        body.font = .systemFont(ofSize: 14)
        body.textColor = .white
        body.isSelectable = false
        body.maximumNumberOfLines = 0
        body.lineBreakMode = .byWordWrapping
        scroll.documentView = body
        hints.font = .systemFont(ofSize: 12, weight: .medium)
        hints.textColor = NSColor(white: 0.75, alpha: 1)
        addSubview(scroll)
        addSubview(hints)
    }
    required init?(coder: NSCoder) { fatalError() }

    func reset() {
        closing = ""
        answer = ""
        steps = ""
        body.stringValue = ""
        dismissed = false
        copied = nil
        scroll.contentView.scroll(to: .zero)
    }

    func stream(_ text: String, _ labels: [String], _ completed: Int) {
        guard !dismissed else { return }
        // Checklist-only updates carry empty text.
        if !text.isEmpty && text != answer {
            copied = nil
            answer = text
        }
        let count = min(labels.count, max(0, completed))
        plan(PlanChecklist(labels.enumerated().map { i, label in
            .init(label, i < count ? .verified : i == count ? .running : .pending)
        }))
    }

    func plan(_ plan: PlanChecklist) {
        let items = plan.items
        let index = items.firstIndex { $0.state == .running || $0.state == .failed }
            ?? items.firstIndex { $0.state == .pending } ?? items.count
        let start = max(0, min(index - 1, items.count - 3))
        let rows = items.dropFirst(start).prefix(3).map { item in
            let mark = switch item.state {
            case .verified: "✓"
            case .failed: "×"
            case .running: "›"
            case .pending: "·"
            }
            return mark + "   " + item.label
        }
        let count = items.filter { $0.state == .verified }.count
        steps = items.isEmpty ? "" : "\(count) of \(items.count) complete\n" + rows.joined(separator: "\n")
    }

    func finish(_ detail: String) {
        steps = ""
        closing = detail == answer ? "" : detail
    }

    func fit(width: CGFloat) -> CGFloat {
        guard hasContent else { return 0 }
        let text = [steps, answer, closing].filter { !$0.isEmpty }.joined(separator: "\n\n")
        if body.stringValue != text { body.stringValue = text }
        let w = width - 36
        let height = ceil(body.sizeThatFits(NSSize(width: w, height: .greatestFiniteMagnitude)).height)
        let visible = min(floor(152 / lineHeight) * lineHeight, height)
        let y: CGFloat = hasAnswer ? 32 : 12
        frame.size = NSSize(width: width, height: visible + y + 4)
        scroll.frame = NSRect(x: 16, y: y, width: w + 4, height: visible)
        body.frame = NSRect(x: 0, y: 0, width: w, height: height)
        hints.frame = NSRect(x: 16, y: 8, width: w, height: 18)
        hints.isHidden = !hasAnswer
        let copy = copied.map { $0 ? "Copied" : "Copy failed" } ?? "“copy that”"
        hints.stringValue = (height > visible ? "“read more”     " : "") + copy + "     “close”"
        return frame.height
    }

    func control(_ words: String, dryRun: Bool, copy: (String) -> Bool) -> Bool {
        guard hasAnswer else { return false }
        guard words.count <= 120 else { return false }
        var command = Transcript.normalize(words, maxChars: 240)
        for name in ["spacewalk ", "space walk "] where command.hasPrefix(name) {
            command.removeFirst(name.count)
        }
        switch command {
        case "read more", "more":
            let clip = scroll.contentView
            let last = max(0, body.frame.height - clip.bounds.height)
            let next = clip.bounds.minY >= last - 1 ? 0 : min(last, clip.bounds.minY + max(1, clip.bounds.height - lineHeight))
            clip.scroll(to: NSPoint(x: 0, y: next))
            scroll.reflectScrolledClipView(clip)
        case "copy that":
            guard !dryRun else { return true }
            copied = copy(answer)
        case "close", "close that":
            reset()
            dismissed = true
        default: return false
        }
        return true
    }
}
