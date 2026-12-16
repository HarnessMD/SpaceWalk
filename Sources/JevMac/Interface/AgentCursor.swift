import SwiftUI

/// Place in a mouse-transparent host. Coordinates are local points from the top left.
public struct AgentCursor: View {
    let point: CGPoint
    let paused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduced

    public init(point: CGPoint, paused: Bool) {
        self.point = point
        self.paused = paused
    }

    public var body: some View {
        GeometryReader { space in
            let ink = paused ? Color.yellow : Color(red: 0.36, green: 0.24, blue: 0.96)
            ZStack(alignment: .topLeading) {
                Circle().stroke(.white, lineWidth: 4)
                    .overlay(Circle().stroke(ink, lineWidth: 2))
                    .frame(width: 24, height: 24).position(point)
                Image(systemName: "cursorarrow").font(.system(size: 26, weight: .black))
                    .foregroundStyle(ink).shadow(color: .black, radius: 1)
                    .position(x: point.x + 10, y: point.y + 12)
                Label(paused ? "SpaceWalk paused" : "SpaceWalk acting",
                      systemImage: paused ? "pause.fill" : "play.fill")
                    .font(.headline).padding(.horizontal, 10).padding(.vertical, 5)
                    .foregroundStyle(paused ? Color.black : Color.white)
                    .background(ink, in: Capsule()).shadow(color: .black.opacity(0.25), radius: 3)
                    .fixedSize()
                    .position(x: min(max(86, point.x + 92), space.size.width - 86),
                              y: point.y + 56 < space.size.height ? point.y + 38 : point.y - 30)
            }
            .animation(reduced || paused ? nil : .timingCurve(0.2, 0, 0.2, 1, duration: 0.24), value: point)
            .id(paused || reduced)
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
    }
}

#if DEBUG
struct AgentCursorPreviews: PreviewProvider {
    static var previews: some View {
        HStack {
            AgentCursor(point: CGPoint(x: 30, y: 30), paused: false)
            AgentCursor(point: CGPoint(x: 30, y: 30), paused: true)
        }.frame(width: 500, height: 120)
    }
}
#endif
