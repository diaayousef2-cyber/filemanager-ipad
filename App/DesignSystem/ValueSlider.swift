import SwiftUI

/// A named slider with its value, and a reset button once the value is not the usual one.
/// Works as a row of a form and in a card. `format` shows the value; `editing` tells when a drag starts and ends.
struct ValueSlider: View {
    private let title: String
    @Binding private var value: Double
    private let range: ClosedRange<Double>
    private let step: Double?
    private let usual: Double?
    private let low: String?
    private let high: String?
    private let id: String?
    private let format: (Double) -> String
    private let editing: (Bool) -> Void

    /// - Parameters:
    ///   - usual: the value the reset button goes back to; nil for none.
    ///   - low, high: symbols at the ends.
    init(_ title: String, value: Binding<Double>, in range: ClosedRange<Double>, step: Double? = nil, usual: Double? = nil, low: String? = nil, high: String? = nil,
         id: String? = nil, format: @escaping (Double) -> String = { $0.formatted(.number.precision(.fractionLength(0...2))) }, editing: @escaping (Bool) -> Void = { _ in }) {
        self.title = title; _value = value; self.range = range; self.step = step; self.usual = usual; self.low = low; self.high = high
        self.id = id; self.format = format; self.editing = editing
    }

    private var changed: Bool { usual.map { abs($0 - value) > (step ?? (range.upperBound - range.lowerBound) / 1000) / 2 } ?? false }

    var body: some View {
        VStack(alignment: .leading, spacing: Design.Space.xs) {
            HStack(spacing: Design.Space.s) {
                Text(title).accessibilityHidden(true)
                Spacer(minLength: Design.Space.s)
                if changed {
                    Button(action: reset) { Image(systemName: "arrow.counterclockwise").font(.footnote.weight(.semibold)).frame(width: 32, height: 32).contentShape(Rectangle()) }
                        .buttonStyle(.press).foregroundStyle(Design.accent)
                        .accessibilityLabel("Reset " + title).accessibilityIdentifier((id ?? title) + ".reset")
                        .arrives(scale: 0.5)
                }
                RollingText(format(value), value: value).foregroundStyle(.secondary).accessibilityHidden(true)
            }
            .frame(minHeight: 32)
            slider.accessibilityValue(format(value)).accessibilityIdentifier(id ?? title)
        }
        .motion(Design.Motion.quick, value: changed)
    }

    @ViewBuilder private var slider: some View {
        if let step {
            Slider(value: $value, in: range, step: step) { Text(title) } minimumValueLabel: { end(low) } maximumValueLabel: { end(high) } onEditingChanged: { editing($0) }
        } else {
            Slider(value: $value, in: range) { Text(title) } minimumValueLabel: { end(low) } maximumValueLabel: { end(high) } onEditingChanged: { editing($0) }
        }
    }
    private func end(_ symbol: String?) -> some View {
        Group { if let symbol { Image(systemName: symbol).font(.footnote).foregroundStyle(.secondary) } }.accessibilityHidden(true)
    }
    private func reset() {
        guard let usual else { return }
        editing(true)
        Design.Motion.run { value = usual }
        editing(false)
    }
}
