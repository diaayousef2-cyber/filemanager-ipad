import SwiftUI

/// Text whose digits roll when `value` changes: counts, sizes, clocks.
struct RollingText: View {
    let text: String
    let value: Double
    init(_ text: String, value: Double) { self.text = text; self.value = value }
    init(_ count: Int) { text = count.formatted(); value = Double(count) }
    var body: some View {
        Text(text).monospacedDigit().contentTransition(.numericText(value: value)).motion(Design.Motion.quick, value: text)
    }
}

/// Text that changes every moment, such as bytes and speed: the new numbers simply stand there.
struct SteadyText: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).monospacedDigit().contentTransition(.identity).transaction { $0.animation = nil } }
}

/// One number with its name, for a grid of them.
struct StatTile: View {
    let title: String
    let text: String
    var value: Double = 0
    let symbol: String
    var tint = Design.accent

    init(_ title: String, count: Int, symbol: String, tint: Color = Design.accent) {
        self.title = title; text = count.formatted(); value = Double(count); self.symbol = symbol; self.tint = tint
    }
    init(_ title: String, text: String, value: Double, symbol: String, tint: Color = Design.accent) {
        self.title = title; self.text = text; self.value = value; self.symbol = symbol; self.tint = tint
    }
    var body: some View {
        VStack(alignment: .leading, spacing: Design.Space.s) {
            HStack(spacing: 6) {
                Image(systemName: symbol).foregroundStyle(value > 0 ? tint : .secondary).accessibilityHidden(true)
                Text(title).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
            }
            .font(.footnote.weight(.semibold))
            RollingText(text, value: value).font(Design.Typography.figure).lineLimit(1).minimumScaleFactor(0.5)
        }
        .frame(maxWidth: .infinity, minHeight: 64, alignment: .leading)
        .padding(14)
        .cardSurface(tint: value > 0 ? tint : nil)
        .motion(Design.Motion.quick, value: value > 0)
        .accessibilityElement(children: .ignore).accessibilityLabel(title).accessibilityValue(text)
    }
}

/// As many equal columns as fit, for `StatTile`s and other small cards.
struct TileGrid<Content: View>: View {
    var minimum: CGFloat = 132
    var spacing: CGFloat = Design.Space.s
    @ViewBuilder let content: Content
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: minimum), spacing: spacing)], spacing: spacing) { content }
    }
}
