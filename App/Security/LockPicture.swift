import SwiftUI

/// The lock of the passcode screens, drawn: rings go out from it while it waits, light runs around it while the
/// passcode is checked, and its shackle springs open when the library does.
struct LockPicture: View {
    let open: Bool
    let working: Bool
    var tint = Design.accent
    @ScaledMetric(relativeTo: .largeTitle) private var side: CGFloat = 96
    var body: some View {
        ZStack {
            Ripples(active: !open, tint: tint).frame(width: side * 2, height: side * 2).opacity(open ? 0 : 1)
            Circle().fill(LinearGradient(colors: [tint.opacity(open ? 0.42 : 0.24), tint.opacity(0.08)], startPoint: .topLeading, endPoint: .bottomTrailing))
                .overlay { Circle().strokeBorder(tint.opacity(0.35), lineWidth: 1) }
                .frame(width: side, height: side)
            if working, !open { ProgressRing(size: side).transition(.opacity) }
            VStack(spacing: -side * 0.03) {
                Shackle().stroke(tint.mix(with: .white, by: 0.15), style: StrokeStyle(lineWidth: side * 0.065, lineCap: .round))
                    .frame(width: side * 0.26, height: side * 0.24)
                    .rotationEffect(.degrees(open ? -32 : 0), anchor: .bottomTrailing)
                    .offset(y: open ? -side * 0.035 : 0)
                RoundedRectangle.rounded(side * 0.08)
                    .fill(LinearGradient(colors: [tint.mix(with: .white, by: 0.3), tint], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: side * 0.44, height: side * 0.34)
                    .overlay {
                        Capsule().fill(.white.opacity(0.92)).frame(width: side * 0.055, height: side * 0.13)
                            .rotationEffect(.degrees(open ? 90 : 0))
                    }
            }
            .scaleEffect(open ? 1.12 : 1)
        }
        .frame(width: side * 1.5, height: side * 1.2)
        .motion(Design.Motion.pop, value: open)
        .motion(Design.Motion.fade, value: working)
        .accessibilityHidden(true)
    }
    private struct Shackle: Shape {
        func path(in rect: CGRect) -> Path {
            var path = Path()
            let radius = rect.width / 2
            path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + radius))
            path.addArc(center: CGPoint(x: rect.midX, y: rect.minY + radius), radius: radius, startAngle: .degrees(180), endAngle: .degrees(0), clockwise: false)
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            return path
        }
    }
}
