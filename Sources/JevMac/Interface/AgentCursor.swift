import SwiftUI

/// Shared by the renderer and takeover handler. Sample before replacing the phase.
public struct CursorFlight: Equatable, Sendable {
    public let from: CGPoint
    public let target: CGPoint
    public let started: Date
    public let duration: TimeInterval

    /// Use the runner's travelMs unchanged, including short hops and skipped travel.
    public init(from: CGPoint, target: CGPoint, started: Date, travelMs: Int) {
        self.from = from
        self.target = target
        self.started = started
        duration = Double(max(0, travelMs)) / 1000
    }

    var control: CGPoint {
        let arc = min(70, hypot(target.x - from.x, target.y - from.y) * 0.22)
        return CGPoint(x: (from.x + target.x) / 2, y: max(0, (from.y + target.y) / 2 - arc))
    }

    public func position(at date: Date, reduceMotion: Bool = false) -> CGPoint {
        if reduceMotion || duration == 0 || date >= started.addingTimeInterval(duration) { return target }
        return position(progress: date.timeIntervalSince(started) / duration)
    }

    func position(progress: Double) -> CGPoint {
        let p = min(1, max(0, progress))
        let t = p * p * (3 - 2 * p)
        let u = 1 - t
        return CGPoint(x: u*u*from.x + 2*u*t*control.x + t*t*target.x,
                       y: u*u*from.y + 2*u*t*control.y + t*t*target.y)
    }
}

/// Local, top-left coordinates. The shell never moves the system pointer through this view.
public struct AgentCursor: View {
    public enum Phase: Equatable {
        case acting, paused, typing, waiting, showMe, idle
        case travel(CursorFlight)
        case click(started: Date)
        case borrowing

        func label(step: String?) -> String? {
            switch self {
            case .showMe: step ?? "Look here"
            case .idle: nil
            case .paused: "SpaceWalk paused"
            case .waiting: "Waiting for you"
            case .typing: "SpaceWalk typing"
            case .borrowing: "Your pointer"
            case .acting, .travel, .click: step ?? "SpaceWalk acting"
            }
        }
    }

    let point: CGPoint
    let step: String?
    let phase: Phase
    let clear: (@MainActor () -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduced

    public init(point: CGPoint, phase: Phase, step: String? = nil, clear: (@MainActor () -> Void)? = nil) {
        if case .travel(let flight) = phase { self.point = flight.target }
        else { self.point = point }
        self.step = step
        self.phase = phase
        self.clear = phase == .paused || phase == .showMe ? clear : nil
    }

    public init(point: CGPoint, paused: Bool) {
        self.init(point: point, phase: paused ? .paused : .acting)
    }

    var duration: TimeInterval {
        switch phase {
        case .travel(let flight): reduced ? min(0.10, flight.duration) : flight.duration
        case .click: reduced ? 0 : 0.30
        default: 0
        }
    }

    var start: Date? {
        switch phase {
        case .travel(let flight): flight.started
        case .click(let date): date
        default: nil
        }
    }

    public var body: some View {
        if let start, duration > 0 {
            // A bounded schedule stops drawing after arrival, including in previews.
            let frames = Int(min(120, ceil(duration * 60)))
            TimelineView(.explicit((0...frames).map { start.addingTimeInterval(duration * Double($0) / Double(frames)) })) { tick in
                frame(progress: tick.date >= start.addingTimeInterval(duration) ? 1 : max(0, tick.date.timeIntervalSince(start) / duration))
            }
        } else {
            frame(progress: 1)
        }
    }

    @ViewBuilder func frame(progress: Double) -> some View {
        if let label = phase.label(step: step) {
            visibleFrame(progress: progress, label: label)
        }
    }

    private func visibleFrame(progress: Double, label: String) -> some View {
        GeometryReader { space in
            let paused = phase == .paused
            let ink = paused ? Color.yellow : Color(red: 0.36, green: 0.24, blue: 0.96)
            let path = route()
            let t = progress * progress * (3 - 2 * progress)
            let tip = position(progress)
            ZStack(alignment: .topLeading) {
                if case .travel = phase, !reduced, progress < 1 {
                    path.stroke(ink, style: StrokeStyle(lineWidth: 2, dash: [4, 5]))
                }
                if case .click = phase, !reduced, progress < 1 {
                    Circle().stroke(ink.opacity(1 - progress), lineWidth: 2)
                        .frame(width: 24 + 44 * t, height: 24 + 44 * t).position(point)
                }
                Circle().stroke(paused ? .black : .white, lineWidth: 5)
                    .overlay(Circle().stroke(ink, lineWidth: 2))
                    .frame(width: 24, height: 24).position(tip)
                if phase != .borrowing {
                    ZStack {
                        ForEach(0..<8) { i in
                            Image(systemName: "cursorarrow")
                                .foregroundStyle(paused ? Color.black : Color.white)
                                .offset(x: 1.5 * cos(Double(i) * .pi / 4), y: 1.5 * sin(Double(i) * .pi / 4))
                        }
                        Image(systemName: "cursorarrow").foregroundStyle(ink)
                    }
                    .font(.system(size: 26, weight: .black))
                    .position(x: tip.x + 10, y: tip.y + 12)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            HStack(spacing: 6) {
                Label(label, systemImage: symbol)
                    .lineLimit(1).frame(maxWidth: 150)
                if let clear {
                    Button(action: clear) { Image(systemName: "xmark").padding(4) }
                        .buttonStyle(.plain).accessibilityLabel("Clear pointer guide")
                }
            }
            .font(.headline).padding(.horizontal, 10).padding(.vertical, 5)
            .foregroundStyle(paused ? Color.black : Color.white)
            .background(ink, in: Capsule()).shadow(color: .black.opacity(0.25), radius: 3)
            .fixedSize().allowsHitTesting(clear != nil)
            .position(x: min(max(102, tip.x + 102), space.size.width - 102),
                      y: tip.y + 56 < space.size.height ? tip.y + 38 : tip.y - 30)
        }
        .opacity(reduced && duration > 0 ? progress : 1)
    }

    private var symbol: String {
        switch phase {
        case .showMe: "eye.fill"
        case .idle: "cursorarrow"
        case .paused: "pause.fill"
        case .typing: "text.cursor"
        case .waiting: "hand.raised.fill"
        case .borrowing: "cursorarrow"
        default: "play.fill"
        }
    }

    private func position(_ progress: Double) -> CGPoint {
        guard case .travel(let flight) = phase, !reduced else { return point }
        return flight.position(progress: progress)
    }

    private func route() -> Path {
        Path { path in
            guard case .travel(let flight) = phase else { return }
            path.move(to: flight.from)
            path.addQuadCurve(to: point, control: flight.control)
        }
    }
}

#if DEBUG
struct AgentCursorPreviews: PreviewProvider {
    static var previews: some View {
        HStack {
            AgentCursor(point: CGPoint(x: 30, y: 30), phase: .showMe, step: "Launch notes", clear: {})
            AgentCursor(point: CGPoint(x: 30, y: 30), paused: true)
        }.frame(width: 500, height: 120)
    }
}
#endif
