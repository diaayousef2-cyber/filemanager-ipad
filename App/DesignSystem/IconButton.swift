import SwiftUI

/// A symbol in a bar with its 44-point target, optional count and highlight. The label of `IconButton`,
/// and of a `Menu` in the same bar. A changed symbol morphs.
struct IconLabel: View {
    let symbol: String
    var badge = 0
    var tint: Color? = nil
    var size: CGFloat = Design.Size.touch
    var body: some View {
        Image(systemName: symbol)
            .font(size >= Design.Size.primary ? Font.title2.weight(.semibold) : Design.Typography.icon)
            .contentTransition(.symbolEffect(.replace))
            .foregroundStyle(tint ?? Color.primary)
            .frame(minWidth: size, minHeight: size)
            .contentShape(Rectangle())
            .contentShape(.hoverEffect, Circle())
            .overlay(alignment: .topTrailing) { if badge > 0 { CountBadge(count: badge).offset(x: 1, y: 3).arrives(scale: 0.4) } }
            .motion(Design.Motion.quick, value: badge)
            .motion(Design.Motion.quick, value: symbol)
            .hoverEffect(.highlight)
    }
}

/// A number on a control.
struct CountBadge: View {
    let count: Int
    var body: some View {
        Text(count > 99 ? "99+" : count.formatted())
            .font(Design.Typography.badge).contentTransition(.numericText(value: Double(count)))
            .foregroundStyle(Design.onAccent)
            .padding(.horizontal, 5).padding(.vertical, 1).frame(minWidth: 17)
            .background(Design.accent, in: Capsule())
            .accessibilityHidden(true).allowsHitTesting(false)
    }
}

/// An icon-only button. In a bar it is plain; on its own over content it is a circle of glass (`glass`).
/// Always has a spoken name, a pointer tooltip and a large-text preview.
struct IconButton: View {
    let title: String
    let symbol: String
    var badge = 0
    var tint: Color? = nil
    var size: CGFloat = Design.Size.touch
    var glass: GlassTone? = nil
    var role: ButtonRole? = nil
    let action: () -> Void

    init(_ title: String, symbol: String, badge: Int = 0, tint: Color? = nil, size: CGFloat = Design.Size.touch, glass: GlassTone? = nil,
         role: ButtonRole? = nil, action: @escaping () -> Void) {
        self.title = title; self.symbol = symbol; self.badge = badge; self.tint = tint; self.size = size; self.glass = glass; self.role = role; self.action = action
    }
    var body: some View {
        Button(role: role, action: action) {
            if let glass { IconLabel(symbol: symbol, badge: badge, tint: color, size: size).floatingGlass(glass, in: Circle(), interactive: true) }
            else { IconLabel(symbol: symbol, badge: badge, tint: color, size: size) }
        }
        .buttonStyle(.press)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityValue(badge > 0 ? badge.formatted() : "")
        .accessibilityShowsLargeContentViewer { Label(title, systemImage: symbol) }
    }
    private var color: Color? { tint ?? (role == .destructive ? Design.danger : nil) }
}

/// An on/off icon button whose symbol morphs: mute, shuffle, repeat, pin.
struct SymbolToggle: View {
    let title: String
    let on: String
    let off: String
    @Binding var isOn: Bool
    var tint = Design.accent
    var size: CGFloat = Design.Size.touch
    var glass: GlassTone? = nil

    init(_ title: String, on: String, off: String, isOn: Binding<Bool>, tint: Color = Design.accent, size: CGFloat = Design.Size.touch, glass: GlassTone? = nil) {
        self.title = title; self.on = on; self.off = off; _isOn = isOn; self.tint = tint; self.size = size; self.glass = glass
    }
    var body: some View {
        IconButton(title, symbol: isOn ? on : off, tint: isOn ? tint : nil, size: size, glass: glass) {
            Haptics.select()
            Design.Motion.run(Design.Motion.quick) { isOn.toggle() }
        }
        .accessibilityRepresentation { Toggle(title, isOn: $isOn) }
    }
}
