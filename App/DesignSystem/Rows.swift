import SwiftUI

/// A symbol on a small colored tile: the badge of a topic. Filled for what is on or stands alone, soft
/// (tinted, in its own color) for things in lists.
struct SymbolTile: View {
    let symbol: String
    var tint = Design.accent
    var filled = false
    /// Larger on feature tiles and headers; scales with the text either way.
    var scale: CGFloat = 1
    @ScaledMetric(relativeTo: .body) private var unit: CGFloat = 32
    var body: some View {
        let side = unit * scale
        Image(systemName: symbol)
            .font(.system(size: side * 0.5, weight: .semibold)).symbolRenderingMode(.hierarchical)
            .contentTransition(.symbolEffect(.replace))
            .foregroundStyle(filled ? Design.onAccent : tint)
            .frame(width: side, height: side)
            .background { SymbolPlate(tint: tint, filled: filled, radius: side * 0.3) }
            .accessibilityHidden(true)
    }
}
private struct SymbolPlate: View {
    let tint: Color
    let filled: Bool
    let radius: CGFloat
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let colors = filled ? [tint.mix(with: .white, by: 0.16), tint.mix(with: .black, by: 0.12)] : [tint.opacity(0.26), tint.opacity(0.12)]
        shape.fill(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing))
            .overlay { shape.strokeBorder(.white.opacity(filled ? 0.22 : 0.06), lineWidth: 0.75) }
    }
}

private struct TopicTintKey: EnvironmentKey { static let defaultValue: Color? = nil }
extension EnvironmentValues {
    /// The color of the page's topic: badges of its rows take it unless they have their own.
    var topicTint: Color? { get { self[TopicTintKey.self] } set { self[TopicTintKey.self] = newValue } }
}

/// A switch in a form with the badge of what it switches.
struct SettingToggle: View {
    private let title: String
    private let detail: String?
    private let symbol: String
    @Binding private var isOn: Bool
    init(_ title: String, detail: String? = nil, symbol: String, isOn: Binding<Bool>) { self.title = title; self.detail = detail; self.symbol = symbol; _isOn = isOn }
    var body: some View { Toggle(isOn: $isOn) { RowLabel(title, detail: detail, symbol: symbol) } }
}

/// The label of a row in a list, form or card: symbol, title, a second line, and a value at the end.
/// Use it for `NavigationLink`, `Button`, `Toggle`, `Picker` and `LabeledContent` labels alike.
/// Its colors are named (`Color.secondary`): inside a button of a list `.primary` and `.secondary` are shades of the accent.
struct RowLabel: View {
    let title: String
    var detail: String?
    var symbol: String?
    var tint: Color?
    var filled: Bool
    var value: String?
    var destructive: Bool
    @Environment(\.topicTint) private var topic
    @Environment(\.dynamicTypeSize) private var type

    init(_ title: String, detail: String? = nil, symbol: String? = nil, tint: Color? = nil, filled: Bool = false, value: String? = nil, destructive: Bool = false) {
        self.title = title; self.detail = detail; self.symbol = symbol; self.tint = destructive ? Design.danger : tint
        self.filled = filled; self.value = value; self.destructive = destructive
    }
    var body: some View {
        HStack(spacing: Design.Space.m) {
            if let symbol { SymbolTile(symbol: symbol, tint: tint ?? topic ?? Design.accent, filled: filled) }
            VStack(alignment: .leading, spacing: Design.Space.xxs) {
                Text(title).foregroundStyle(destructive ? Design.danger : Color.primary)
                if let detail { Text(detail).font(.footnote).foregroundStyle(Design.detailInk) }
                if type.isAccessibilitySize, let value { trailing(value) }
            }
            .fixedSize(horizontal: false, vertical: true)
            if !type.isAccessibilitySize, let value {
                Spacer(minLength: Design.Space.s)
                trailing(value).lineLimit(1)
            }
        }
        .frame(minHeight: 34)
        .accessibilityElement(children: .combine)
    }
    private func trailing(_ text: String) -> some View {
        Text(text).font(.subheadline.weight(.medium)).foregroundStyle(Design.detailInk)
            .contentTransition(.numericText()).motion(Design.Motion.quick, value: text)
    }
}

private struct ReadableColumn: ViewModifier {
    let maximum: CGFloat
    @State private var width: CGFloat = 0
    func body(content: Content) -> some View {
        content
            .contentMargins(.horizontal, max(Design.Space.l, (width - maximum) / 2), for: .scrollContent)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }
}

extension View {
    /// Keeps the rows of a full-window form or list in a readable column in the middle; the page still scrolls edge to edge.
    func readableColumn(_ maximum: CGFloat = Design.Size.column) -> some View { modifier(ReadableColumn(maximum: maximum)) }
}
