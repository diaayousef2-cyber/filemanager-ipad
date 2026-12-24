import SwiftUI
import FileManagerCore

/// Design tokens shared by every screen. Feature code uses these and the components beside them,
/// never its own durations, curves, radii, shadows or colors (see audit/polish/DESIGN-SYSTEM.md).
enum Design {
    /// Spacing scale.
    enum Space {
        static let xxs: CGFloat = 2, xs: CGFloat = 4, s: CGFloat = 8, m: CGFloat = 12, l: CGFloat = 16, xl: CGFloat = 24, xxl: CGFloat = 32
    }
    /// Corner radii: small badges, controls, tiles and cells, panels and sheets. Always continuous
    /// (`.rounded(_:)`); controls that float are capsules or circles.
    enum Radius {
        static let small: CGFloat = 6, control: CGFloat = 12, tile: CGFloat = 16, card: CGFloat = 22, panel: CGFloat = 26
        /// The radius that runs parallel to an outer corner, `inset` points inside it.
        static func inside(_ outer: CGFloat, inset: CGFloat) -> CGFloat { max(small, outer - inset) }
    }
    /// Touch target sizes and the widths text stays readable at.
    enum Size {
        static let touch: CGFloat = 44, primary: CGFloat = 56
        /// The widest a column of rows or a floating message gets.
        static let column: CGFloat = 680, message: CGFloat = 520
    }
    /// Text styles by what the text is for. All follow Dynamic Type.
    enum Typography {
        static let hero = Font.largeTitle.weight(.bold)
        /// The one number a card is about.
        static let figure = Font.system(.title, design: .rounded, weight: .bold).monospacedDigit()
        /// The heading of a card, beside its symbol.
        static let heading = Font.subheadline.weight(.semibold)
        static let title = Font.title2.bold()
        static let panel = Font.headline
        static let row = Font.body
        static let detail = Font.subheadline
        static let caption = Font.caption
        /// Numbers that change in place: progress, clocks, counts.
        static let readout = Font.subheadline.monospacedDigit()
        static let badge = Font.caption2.weight(.bold).monospacedDigit()
        /// Symbols in bars and icon buttons.
        static let icon = Font.title3.weight(.medium)
    }
    /// How far above the page something floats.
    enum Elevation {
        case flat, raised, floating, lifted
        var opacity: Double { switch self { case .flat: 0; case .raised: 0.08; case .floating: 0.14; case .lifted: 0.26 } }
        var radius: CGFloat { switch self { case .flat: 0; case .raised: 6; case .floating: 14; case .lifted: 22 } }
        var y: CGFloat { switch self { case .flat: 0; case .raised: 2; case .floating: 5; case .lifted: 10 } }
    }
}

extension View {
    /// The shadow of something at this height. Content that lies on the page has none.
    func elevation(_ level: Design.Elevation) -> some View {
        shadow(color: .black.opacity(level.opacity), radius: level.radius, y: level.y)
    }
}

extension CALayer {
    /// The same shadow for UIKit views. Give the layer a `shadowPath` when its shape is known.
    func elevate(_ level: Design.Elevation) {
        shadowColor = UIColor.black.cgColor
        shadowOpacity = Float(level.opacity); shadowRadius = level.radius
        shadowOffset = CGSize(width: 0, height: level.y)
    }
}

extension Shape where Self == RoundedRectangle {
    /// A continuous rounded rectangle: `.background(Design.panel, in: .rounded())`.
    static func rounded(_ radius: CGFloat = Design.Radius.tile) -> RoundedRectangle {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
    }
}
