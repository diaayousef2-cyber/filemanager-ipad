import SwiftUI

/// A small rounded label in content: a filter, a tag, a removable token. Not glass.
struct Chip: View {
    let title: String
    var symbol: String? = nil
    var count: Int? = nil
    var selected = false
    var tint = Design.accent
    /// Shows a remove button inside the chip.
    var remove: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 6) {
            if let symbol { Image(systemName: symbol).font(.footnote.weight(.semibold)).accessibilityHidden(true) }
            Text(title).font(.subheadline.weight(selected ? .semibold : .medium)).lineLimit(1)
            if let count { Text(count.formatted()).font(.footnote.monospacedDigit()).opacity(0.7).contentTransition(.numericText(value: Double(count))) }
            if let remove {
                Button(action: remove) { Image(systemName: "xmark").font(.caption.weight(.bold)).frame(width: 24, height: 24).contentShape(Rectangle()) }
                    .buttonStyle(.press).accessibilityLabel("Remove " + title)
            }
        }
        .foregroundStyle(selected ? Design.onAccent : Color.primary)
        .padding(.leading, 14).padding(.trailing, remove == nil ? 14 : 6)
        .frame(minHeight: 34)
        .background(selected ? tint : Design.fill, in: Capsule())
        .contentShape(.hoverEffect, Capsule())
        .motion(Design.Motion.quick, value: selected)
        .motion(Design.Motion.quick, value: count)
    }
}

/// One choice out of several as a row of pills; the highlight slides to the chosen one. Scrolls when it
/// does not fit. For two to four short words inside a form use `Picker` with `.segmented`.
struct FilterPills<Value: Hashable>: View {
    struct Option: Identifiable {
        let value: Value
        let title: String
        var symbol: String? = nil
        var count: Int? = nil
        var id: Value { value }
    }
    let options: [Option]
    @Binding var selection: Value
    @Namespace private var space

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: Design.Space.xs) {
                ForEach(options) { option in pill(option) }
            }
            .padding(.horizontal, Design.Space.xxs)
        }
        .scrollIndicators(.hidden).scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .motion(Design.Motion.quick, value: selection)
        .accessibilityElement(children: .contain)
    }
    private func pill(_ option: Option) -> some View {
        let selected = option.value == selection
        return Button { if !selected { Haptics.select(); selection = option.value } } label: {
            HStack(spacing: 6) {
                if let symbol = option.symbol { Image(systemName: symbol).font(.footnote.weight(.semibold)) }
                Text(option.title).font(.subheadline.weight(.medium)).lineLimit(1)
                if let count = option.count { Text(count.formatted()).font(.footnote.monospacedDigit()).opacity(0.7).contentTransition(.numericText(value: Double(count))) }
            }
            .foregroundStyle(selected ? Design.onAccent : Color.primary)
            .padding(.horizontal, 14).frame(minHeight: 34)
            .background {
                if selected { Capsule().fill(Design.accent).matchedGeometryEffect(id: "selection", in: space) }
            }
            .padding(.vertical, 5).contentShape(Rectangle()).contentShape(.hoverEffect, Capsule())
            .hoverEffect(.highlight)
        }
        .buttonStyle(.pressCard)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
