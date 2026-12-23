import SwiftUI

/// A symbol on a small colored tile, in front of a row.
struct SymbolTile: View {
    let symbol: String
    var tint = Design.accent
    /// Filled for places and settings pages; soft for actions and things in lists.
    var filled = true
    @ScaledMetric(relativeTo: .body) private var side: CGFloat = 30
    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: side * 0.54, weight: .semibold)).symbolRenderingMode(.hierarchical)
            .foregroundStyle(filled ? Color.white : tint)
            .frame(width: side, height: side)
            .background(filled ? AnyShapeStyle(tint.gradient) : AnyShapeStyle(tint.opacity(0.14)), in: .rounded(side * 0.26))
            .accessibilityHidden(true)
    }
}

/// The label of a row in a list, form or card: symbol, title, a second line, and a value at the end.
/// Use it for `NavigationLink`, `Button`, `Toggle`, `Picker` and `LabeledContent` labels alike.
struct RowLabel: View {
    let title: String
    var detail: String?
    var symbol: String?
    var tint: Color
    var filled: Bool
    var value: String?
    var destructive: Bool

    init(_ title: String, detail: String? = nil, symbol: String? = nil, tint: Color = Design.accent, filled: Bool = true, value: String? = nil, destructive: Bool = false) {
        self.title = title; self.detail = detail; self.symbol = symbol; self.tint = destructive ? Design.danger : tint
        self.filled = filled; self.value = value; self.destructive = destructive
    }
    var body: some View {
        HStack(spacing: Design.Space.m) {
            if let symbol { SymbolTile(symbol: symbol, tint: tint, filled: filled) }
            VStack(alignment: .leading, spacing: Design.Space.xxs) {
                Text(title).foregroundStyle(destructive ? Design.danger : Color.primary)
                if let detail { Text(detail).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
            if let value {
                Spacer(minLength: Design.Space.s)
                Text(value).foregroundStyle(.secondary).lineLimit(1).contentTransition(.numericText()).motion(Design.Motion.quick, value: value)
            }
        }
        .frame(minHeight: 34)
        .accessibilityElement(children: .combine)
    }
}

/// A panel on the canvas, for screens that are not lists.
struct Card<Content: View>: View {
    var padding: CGFloat = Design.Space.l
    @ViewBuilder let content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: Design.Space.m) { content }
            .padding(padding).frame(maxWidth: .infinity, alignment: .leading)
            .background(Design.panel, in: .rounded(Design.Radius.panel))
    }
}

/// A card with a heading above and an explanation below, like a section of a form.
struct CardSection<Content: View>: View {
    private let title: String
    private let footer: String?
    private let content: Content
    init(_ title: String, footer: String? = nil, @ViewBuilder content: () -> Content) { self.title = title; self.footer = footer; self.content = content() }
    var body: some View {
        VStack(alignment: .leading, spacing: Design.Space.s) {
            Text(title).font(.headline).padding(.horizontal, Design.Space.xs).accessibilityAddTraits(.isHeader)
            Card { content }
            if let footer { Text(footer).font(.footnote).foregroundStyle(.secondary).padding(.horizontal, Design.Space.xs) }
        }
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
