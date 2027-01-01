import SwiftUI

/// Every tappable thing gives under the finger and springs back.
struct PressStyle: ButtonStyle {
    var scale: CGFloat = 0.9
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            // All of its frame takes the tap, not only what is drawn: a ring or a line symbol is mostly holes.
            .contentShape(Rectangle())
            .scaleEffect(configuration.isPressed && !reduceMotion ? scale : 1)
            .opacity(enabled ? (configuration.isPressed ? 0.65 : 1) : 0.32)
            .animation(configuration.isPressed ? .easeOut(duration: 0.08) : Design.Motion.quick, value: configuration.isPressed)
            .motion(Design.Motion.quick, value: enabled)
    }
}

extension ButtonStyle where Self == PressStyle {
    /// Icons and small controls.
    static var press: PressStyle { PressStyle() }
    /// Cards, tiles and rows: wide things move less.
    static var pressCard: PressStyle { PressStyle(scale: 0.97) }
}

extension View {
    /// The one main action of a screen: large, tinted glass. `role` colors a destructive one.
    func primaryAction(destructive: Bool = false) -> some View {
        buttonStyle(.glassProminent).buttonBorderShape(.capsule).controlSize(.large).tint(destructive ? Design.danger : Design.accent)
    }
    /// Beside or under the main action.
    func secondaryAction() -> some View {
        buttonStyle(.glass).buttonBorderShape(.capsule).controlSize(.large)
    }
    /// A small text button inside a row, banner or card. It lies on content, so it is not glass.
    func rowAction(prominent: Bool = false) -> some View {
        modifier(RowAction(prominent: prominent))
    }
}

/// The swipe action of a row that closes, removes or deletes it. Red by itself: the app's accent is a tint around
/// everything, and it wins over the red that iPadOS gives a destructive action.
struct SwipeRemove: View {
    private let title: String
    private let symbol: String
    private let action: () -> Void
    init(_ title: String, symbol: String = "trash", action: @escaping () -> Void) { self.title = title; self.symbol = symbol; self.action = action }
    var body: some View { Button(title, systemImage: symbol, role: .destructive, action: action).tint(Design.danger) }
}

private struct RowAction: ViewModifier {
    let prominent: Bool
    func body(content: Content) -> some View { content.buttonStyle(RowActionStyle(prominent: prominent)) }
}

private struct RowActionStyle: ButtonStyle {
    let prominent: Bool
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        let destructive = configuration.role == .destructive
        let color = destructive ? Design.danger : Design.accent
        configuration.label
            .font(.subheadline.weight(.semibold)).lineLimit(1)
            .foregroundStyle(prominent ? Design.onAccent : color)
            .padding(.horizontal, 14).frame(minHeight: 34)
            .background(prominent ? color : color.opacity(0.14), in: Capsule())
            .opacity(enabled ? (configuration.isPressed ? 0.6 : 1) : 0.4)
            // The target reaches past the pill to a full 44 points.
            .padding(.vertical, 5).contentShape(Rectangle()).contentShape(.hoverEffect, Capsule())
            .hoverEffect(.highlight)
            .animation(Design.Motion.fade, value: configuration.isPressed)
    }
}
