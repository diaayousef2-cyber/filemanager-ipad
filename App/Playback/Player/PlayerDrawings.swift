import SwiftUI
import FileManagerCore

// Drawn parts of the player's and the editors' panels.

/// The speed as a dial: the needle swings to it, the arc fills up to it, 1× stands at its own mark.
struct SpeedDial: View {
    let speed: Double
    let range: ClosedRange<Double>
    private static let sweep = 240.0
    var body: some View {
        let place = PlaybackSpeed.fraction(of: speed), tint = speed == 1 ? Design.accent : speed < 1 ? Design.Topic.web.color : Design.Topic.tools.color
        ZStack {
            Arc(from: 0, to: 1).stroke(tint.opacity(0.16), style: StrokeStyle(lineWidth: 12, lineCap: .round))
            Arc(from: 0, to: place).stroke(LinearGradient(colors: [tint.opacity(0.55), tint], startPoint: .leading, endPoint: .trailing), style: StrokeStyle(lineWidth: 12, lineCap: .round))
            ForEach(PlaybackSpeed.presets.filter(range.contains), id: \.self) { mark in
                Capsule().fill(mark == 1 ? Design.accent : Color.secondary.opacity(0.45)).frame(width: mark == 1 ? 3 : 2, height: mark == 1 ? 12 : 7)
                    .offset(y: -58).rotationEffect(.degrees(Self.angle(PlaybackSpeed.fraction(of: mark))))
            }
            Capsule().fill(tint).frame(width: 5, height: 50).offset(y: -25).rotationEffect(.degrees(Self.angle(place)))
            Circle().fill(tint.gradient).frame(width: 18, height: 18)
        }
        .frame(width: 168, height: 168)
        // The open side of the ring holds nothing.
        .padding(.bottom, -30)
        .motion(Design.Motion.lift, value: speed)
        .accessibilityHidden(true)
    }
    /// Straight up is the middle.
    nonisolated static func angle(_ fraction: Double) -> Double { -sweep / 2 + sweep * min(1, max(0, fraction)) }
    private struct Arc: Shape {
        let from: Double
        var to: Double
        var animatableData: Double { get { to } set { to = newValue } }
        func path(in rect: CGRect) -> Path {
            var path = Path()
            path.addArc(center: CGPoint(x: rect.midX, y: rect.midY), radius: min(rect.width, rect.height) / 2 - 6,
                        startAngle: .degrees(SpeedDial.angle(from) - 90), endAngle: .degrees(SpeedDial.angle(to) - 90), clockwise: false)
            return path
        }
    }
}

/// How subtitles will look, over a film that is not there.
struct SubtitleSample: View {
    let size: Double
    let background: Bool
    let yellow: Bool
    var lift = 0.06
    var body: some View {
        ZStack(alignment: .bottom) {
            SampleScene(evening: true)
            Text("Like this, over a film.")
                .font(.system(size: 15 * size, weight: .semibold))
                .foregroundStyle(yellow ? Color.yellow : Color.white)
                .shadow(color: .black.opacity(background ? 0 : 0.9), radius: 2, y: 1)
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(Color.black.opacity(background ? 0.62 : 0), in: .rounded(Design.Radius.small))
                .padding(.bottom, 4 + 150 * lift)
        }
        .frame(height: 150).clipped()
        .motion(Design.Motion.quick, value: size).motion(Design.Motion.quick, value: background).motion(Design.Motion.quick, value: yellow).motion(Design.Motion.quick, value: lift)
        .accessibilityHidden(true)
    }
}

/// Shapes of a picture to choose from, each drawn in its own proportions; the chosen one is filled.
struct ShapeTiles<Value: Hashable>: View {
    struct Option: Identifiable {
        let value: Value
        let title: String
        /// Nil: no shape of its own.
        let aspect: Double?
        var symbol = "rectangle.dashed"
        var id: Value { value }
    }
    let options: [Option]
    @Binding var selection: Value
    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: Design.Space.s) { ForEach(options) { option in tile(option) } }.padding(.vertical, Design.Space.xxs)
        }
        .scrollIndicators(.hidden).scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .motion(Design.Motion.quick, value: selection)
        .accessibilityElement(children: .contain)
    }
    private func tile(_ option: Option) -> some View {
        let chosen = option.value == selection, tint = chosen ? Design.accent : Design.Topic.calm.color
        return Button { if !chosen { Haptics.select(); selection = option.value } } label: {
            VStack(spacing: Design.Space.xs) {
                ZStack {
                    if let aspect = option.aspect {
                        let size = aspect >= 1 ? CGSize(width: 40, height: 40 / aspect) : CGSize(width: 40 * aspect, height: 40)
                        RoundedRectangle(cornerRadius: 5, style: .continuous).fill(tint.opacity(chosen ? 0.9 : 0.18))
                            .overlay { RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(tint, lineWidth: 1.5) }
                            .frame(width: size.width, height: size.height)
                    } else { Image(systemName: option.symbol).font(.title2.weight(.medium)).foregroundStyle(tint) }
                }
                .frame(width: 44, height: 44)
                Text(option.title).font(.caption.weight(chosen ? .bold : .medium)).foregroundStyle(chosen ? Color.primary : Color.secondary).lineLimit(1)
            }
            .padding(.horizontal, Design.Space.s).padding(.vertical, Design.Space.s).frame(minWidth: 72)
            .background(chosen ? Design.accent.opacity(0.14) : Design.fill, in: .rounded(Design.Radius.control))
            .overlay { RoundedRectangle.rounded(Design.Radius.control).strokeBorder(Design.accent, lineWidth: chosen ? 1.5 : 0) }
            .contentShape(.rounded(Design.Radius.control)).hoverEffect(.lift)
        }
        .buttonStyle(.pressCard)
        .accessibilityLabel(option.title).accessibilityAddTraits(chosen ? .isSelected : [])
    }
}
