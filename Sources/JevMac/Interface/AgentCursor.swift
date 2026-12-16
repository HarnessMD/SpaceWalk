import SwiftUI

/// Local, top-left coordinates. The shell never moves the system pointer through this view.
public struct AgentCursor: View {
    public enum Phase: Equatable {
        case acting, paused, typing, waiting
        case travel(from: CGPoint, started: Date)
        case click(started: Date)
        case borrowing(app: String, reason: String, seconds: Int)

        var title: String {
            switch self {
            case .paused: "SpaceWalk paused"
            case .waiting: "Waiting for you"
            case .typing: "SpaceWalk typing"
            case .borrowing: "Real pointer"
            default: "SpaceWalk acting"
            }
        }
    }

    let point: CGPoint
    let phase: Phase
    let clear: (@MainActor () -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduced

    public init(point: CGPoint, phase: Phase, clear: (@MainActor () -> Void)? = nil) {
        self.point = point
        self.phase = phase
        self.clear = clear
    }

    public init(point: CGPoint, paused: Bool) {
        self.init(point: point, phase: paused ? .paused : .acting)
    }

    var duration: TimeInterval {
        switch phase {
        case .travel: reduced ? 0.10 : 0.48
        case .click: reduced ? 0 : 0.30
        default: 0
        }
    }

    var start: Date? {
        switch phase {
        case .travel(_, let date), .click(let date): date
        default: nil
        }
    }

    public var body: some View {
        if let start, duration > 0 {
            // A bounded schedule stops drawing after arrival, including in previews.
            let frames = Int(ceil(duration * 60))
            TimelineView(.explicit((0...frames).map { start.addingTimeInterval(Double($0) / 60) })) { tick in
                frame(progress: min(1, max(0, tick.date.timeIntervalSince(start) / duration)))
            }
        } else {
            frame(progress: 1)
        }
    }

    func frame(progress: Double) -> some View {
        GeometryReader { space in
            let paused = phase == .paused
            let ink = paused ? Color.yellow : Color(red: 0.36, green: 0.24, blue: 0.96)
            let path = route()
            let t = progress * progress * (3 - 2 * progress)
            let tip = reduced || progress >= 1 ? point : path.trimmedPath(from: 0, to: max(0.0001, t)).currentPoint ?? point
            ZStack(alignment: .topLeading) {
                if case .travel = phase, !reduced, progress < 1 {
                    path.stroke(ink, style: StrokeStyle(lineWidth: 2, dash: [4, 5]))
                }
                if case .click = phase, !reduced, progress < 1 {
                    Circle().stroke(ink.opacity(1 - progress), lineWidth: 2)
                        .frame(width: 24 + 44 * t, height: 24 + 44 * t).position(point)
                }
                Circle().stroke(.white, lineWidth: 4)
                    .overlay(Circle().stroke(ink, lineWidth: 2))
                    .frame(width: 24, height: 24).position(tip)
                if case .borrowing(let app, let reason, let seconds) = phase {
                    Text("\(app) needs the real pointer · \(reason) · About \(seconds) s")
                        .padding(8).background(.yellow, in: Capsule()).foregroundStyle(.black)
                        .frame(maxWidth: .infinity)
                } else {
                    Image(systemName: "cursorarrow").font(.system(size: 26, weight: .black))
                        .foregroundStyle(ink).shadow(color: .black, radius: 1)
                        .position(x: tip.x + 10, y: tip.y + 12)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            HStack(spacing: 6) {
                Label(phase.title, systemImage: paused ? "pause.fill" : phase == .typing ? "text.cursor" : "play.fill")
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

    private func route() -> Path {
        Path { path in
            guard case .travel(let from, _) = phase else { return }
            path.move(to: from)
            let arc = min(70, hypot(point.x - from.x, point.y - from.y) * 0.22)
            path.addQuadCurve(to: point, control: CGPoint(x: (from.x + point.x) / 2,
                                                          y: max(0, (from.y + point.y) / 2 - arc)))
        }
    }
}

#if DEBUG
struct AgentCursorPreviews: PreviewProvider {
    static var previews: some View {
        HStack {
            AgentCursor(point: CGPoint(x: 30, y: 30), phase: .acting, clear: {})
            AgentCursor(point: CGPoint(x: 30, y: 30), paused: true)
        }.frame(width: 500, height: 120)
    }
}
#endif
