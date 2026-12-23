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
        VStack(alignment: .leading, spacing: Design.Space.xs) {
            Image(systemName: symbol).font(.footnote.weight(.semibold)).foregroundStyle(value > 0 ? tint : .secondary)
            RollingText(text, value: value).font(.title3.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7)
            Text(title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, minHeight: 64, alignment: .leading)
        .padding(Design.Space.m)
        .background(Design.fill, in: .rounded(Design.Radius.control))
        .motion(Design.Motion.quick, value: value > 0)
        .accessibilityElement(children: .ignore).accessibilityLabel(title).accessibilityValue(text)
    }
}

/// As many equal columns as fit, for `StatTile`s and other small cards.
struct TileGrid<Content: View>: View {
    var minimum: CGFloat = 104
    var spacing: CGFloat = Design.Space.s
    @ViewBuilder let content: Content
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: minimum), spacing: spacing)], spacing: spacing) { content }
    }
}
