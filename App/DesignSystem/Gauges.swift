import SwiftUI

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

