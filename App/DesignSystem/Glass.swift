import SwiftUI

/// What a floating control is made of.
enum GlassTone: Equatable {
    /// Over ordinary content.
    case regular
    /// Over a picture or video that should stay visible; needs white symbols and something dark behind.
    case clear
    /// Marks a selected or primary control.
    case tinted(Color)
}

/// Liquid Glass for controls that float above content. Never for cells or rows, never on other glass:
/// a group of controls shares one surface (`FloatingBar`), or sits in one `ControlCluster` and morphs.
/// With Reduce Transparency it becomes a solid panel, with Increase Contrast it gets an outline.
private struct GlassSurface<S: Shape>: ViewModifier {
    let tone: GlassTone
    let shape: S
    let interactive: Bool
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        if solid {
            content.background(fill, in: shape).overlay { outline(1) }.elevation(.floating)
        } else {
            content.glassEffect(glass, in: shape).overlay { if contrast == .increased { outline(1.5) } }
        }
    }
    private func outline(_ width: CGFloat) -> some View {
        shape.stroke(contrast == .increased ? Color.primary.opacity(0.6) : Design.hairline, lineWidth: width).allowsHitTesting(false)
    }
    private var glass: Glass {
        let base: Glass
        switch tone {
        case .regular: base = .regular
        case .clear: base = .clear
        case .tinted(let color): base = .regular.tint(color)
        }
        return interactive ? base.interactive() : base
    }
    private var fill: AnyShapeStyle {
        switch tone {
        case .regular: AnyShapeStyle(Design.panel)
        case .clear: AnyShapeStyle(Color.black.opacity(0.75))
        case .tinted(let color): AnyShapeStyle(color)
        }
    }
}

extension View {
    /// Puts a control on Liquid Glass. `interactive` when the glass itself is the button.
    func floatingGlass(_ tone: GlassTone = .regular, interactive: Bool = false) -> some View {
        modifier(GlassSurface(tone: tone, shape: Capsule(), interactive: interactive))
    }
    func floatingGlass(_ tone: GlassTone = .regular, in shape: some Shape, interactive: Bool = false) -> some View {
        modifier(GlassSurface(tone: tone, shape: shape, interactive: interactive))
    }
}

extension View {
    /// The ground of a list or a menu of the app's own that floats over content. Not glass: words must be readable over
    /// any picture.
    func floatingPanel(radius: CGFloat = Design.Radius.panel) -> some View {
        background(Design.panel, in: .rounded(radius)).overlay { RoundedRectangle.rounded(radius).strokeBorder(Design.border, lineWidth: 0.75).allowsHitTesting(false) }.elevation(.floating)
    }
}

/// Several controls on one piece of glass: a toolbar that floats over the content.
struct FloatingBar<Content: View>: View {
    var tone = GlassTone.regular
    var spacing: CGFloat = 2
    @ViewBuilder let content: Content
    var body: some View {
        HStack(spacing: spacing) { content }
            .padding(.horizontal, Design.Space.xs + 2).padding(.vertical, Design.Space.xxs)
            .floatingGlass(tone)
            // Bars stay bars at the largest text sizes; long presses show the large content viewer.
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .accessibilityElement(children: .contain)
    }
}

/// Neighbouring pieces of glass that flow into each other as they come, go and move. Give the pieces
/// `glassEffectID(_:in:)` in one namespace and change them inside `Design.Motion.run`.
struct ControlCluster<Content: View>: View {
    var axis = Axis.horizontal
    var spacing: CGFloat = Design.Space.s
    @ViewBuilder let content: Content
    var body: some View {
        GlassEffectContainer(spacing: spacing) {
            if axis == .horizontal { HStack(spacing: spacing) { content } } else { VStack(spacing: spacing) { content } }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }
}
