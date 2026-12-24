import SwiftUI

/// A number as a ring, with whatever belongs in its middle.
struct RingGauge<Middle: View>: View {
    private let value: Double
    private let tint: Color
    private let line: CGFloat
    private let middle: Middle
    @State private var drawn = false
    init(value: Double, tint: Color, line: CGFloat = 10, @ViewBuilder middle: () -> Middle) {
        self.value = value.isFinite ? min(1, max(0, value)) : 0; self.tint = tint; self.line = line; self.middle = middle()
    }
    var body: some View {
        ZStack {
            Circle().stroke(tint.opacity(0.16), lineWidth: line)
            Circle().trim(from: 0, to: drawn ? value : 0)
                .stroke(tint, style: StrokeStyle(lineWidth: line, lineCap: .round))
                .rotationEffect(.degrees(-90)).opacity(value > 0 ? 1 : 0)
            middle
        }
        .padding(line / 2)
        .motion(Design.Motion.fill, value: drawn ? value : 0)
        .onAppear { drawn = true }
    }
}

/// Parts of a whole side by side, each as wide as its share. They grow out of the leading edge, one after
/// another, and glide when the shares change; light passes over them while `counting`.
struct ShareBar: View {
    struct Share: Identifiable, Equatable {
        let id: String
        let amount: Double
        let tint: Color
    }
    let shares: [Share]
    var height: CGFloat = 16
    var counting = false
    @State private var grown = false
    var body: some View {
        let total = max(1, shares.reduce(0) { $0 + $1.amount })
        GeometryReader { space in
            let gaps = CGFloat(max(0, shares.count - 1)) * 3
            HStack(spacing: 3) {
                ForEach(shares) { share in
                    RoundedRectangle(cornerRadius: 3)
                        .fill(LinearGradient(colors: [share.tint.mix(with: .white, by: 0.2), share.tint], startPoint: .top, endPoint: .bottom))
                        .frame(width: grown ? max(4, (space.size.width - gaps) * share.amount / total) : 0)
                }
            }
            .frame(width: space.size.width, alignment: .leading)
            .clipShape(Capsule())
        }
        .frame(height: height)
        .background(Design.fill, in: Capsule())
        .shimmer(counting, radius: height / 2)
        .motion(Design.Motion.fill, value: grown)
        .motion(Design.Motion.fill, value: shares)
        .onAppear { grown = true }
        .accessibilityHidden(true)
    }
}

/// Values over time as bars that rise: speeds, sizes, days.
struct SparkBars: View {
    let values: [Double]
    var tint = Design.accent
    var body: some View {
        let top = max(0.0001, values.max() ?? 0)
        GeometryReader { space in
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(values.indices, id: \.self) { index in
                    Capsule().fill(tint.opacity(0.35 + 0.65 * Double(index + 1) / Double(max(1, values.count))))
                        .frame(height: max(2, space.size.height * values[index] / top))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
        .motion(Design.Motion.progress, value: values)
        .accessibilityHidden(true)
    }
}
