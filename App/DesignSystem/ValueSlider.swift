import SwiftUI

/// A named slider with its value, and a reset button once the value is not the usual one.
/// With `typed`, a tap on the number lets one type it, also beyond the slider's own range: the slider then stands at its end.
/// Works as a row of a form and in a card. `format` shows the value; `editing` tells when a drag starts and ends.
struct ValueSlider: View {
    private let title: String
    @Binding private var value: Double
    private let range: ClosedRange<Double>
    private let step: Double?
    private let usual: Double?
    private let typed: ClosedRange<Double>?
    /// What is typed is this many times the value: 100 for percent.
    private let unit: Double
    private let low: String?
    private let high: String?
    private let id: String?
    private let format: (Double) -> String
    private let editing: (Bool) -> Void

    /// - Parameters:
    ///   - usual: the value the reset button goes back to; nil for none.
    ///   - low, high: symbols at the ends.
    init(_ title: String, value: Binding<Double>, in range: ClosedRange<Double>, step: Double? = nil, usual: Double? = nil, typed: ClosedRange<Double>? = nil, unit: Double = 1, low: String? = nil, high: String? = nil,
         id: String? = nil, format: @escaping (Double) -> String = { $0.formatted(.number.precision(.fractionLength(0...2))) }, editing: @escaping (Bool) -> Void = { _ in }) {
        self.title = title; _value = value; self.range = range; self.step = step; self.usual = usual; self.typed = typed; self.unit = unit; self.low = low; self.high = high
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
                if let typed { TypedNumber(title: title, value: $value, range: typed, unit: unit, text: format(value), id: (id ?? title) + ".number", editing: editing) }
                else { RollingText(format(value), value: value).foregroundStyle(.secondary).accessibilityHidden(true) }
            }
            .frame(minHeight: 32)
            slider.accessibilityValue(format(value)).accessibilityIdentifier(id ?? title)
        }
        .motion(Design.Motion.quick, value: changed)
    }

    /// A typed number past the slider's end shows at its end and is only changed by a drag.
    private var held: Binding<Double> { Binding(get: { min(range.upperBound, max(range.lowerBound, value)) }, set: { value = $0 }) }
    @ViewBuilder private var slider: some View {
        if let step {
            Slider(value: held, in: range, step: step) { Text(title) } minimumValueLabel: { end(low) } maximumValueLabel: { end(high) } onEditingChanged: { editing($0) }
        } else {
            Slider(value: held, in: range) { Text(title) } minimumValueLabel: { end(low) } maximumValueLabel: { end(high) } onEditingChanged: { editing($0) }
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

/// The number of a slider: a tap turns it into a field. Return or a tap elsewhere takes what was typed; a number out
/// of range is brought into it, and says so for a moment.
private struct TypedNumber: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let unit: Double
    let text: String
    let id: String
    let editing: (Bool) -> Void
    @State private var typing = false
    @State private var input = ""
    @State private var corrected = 0
    @FocusState private var focused: Bool

    private func shown(_ number: Double) -> String { (number * unit).formatted(.number.precision(.fractionLength(0...2)).grouping(.never)) }
    private var hint: String { "Type a number, " + bounds }
    private var bounds: String { shown(range.lowerBound) + " – " + shown(range.upperBound) }

    var body: some View {
        HStack(spacing: Design.Space.s) {
            if typing || corrected > 0 { Text(bounds).font(.footnote).foregroundStyle(corrected > 0 ? Design.warning : Color.secondary).transition(.opacity) }
            if typing {
                TextField(title, text: $input).keyboardType(unit == 1 ? .numberPad : .decimalPad).multilineTextAlignment(.trailing).monospacedDigit()
                    .focused($focused).submitLabel(.done).onSubmit(accept)
                    .frame(width: 74).padding(.horizontal, 10).frame(minHeight: 34)
                    .background(Design.fill, in: Capsule()).overlay { Capsule().strokeBorder(Design.accent, lineWidth: 2) }
                    .accessibilityIdentifier(id)
            } else {
                Button { input = shown(value); typing = true; focused = true } label: {
                    RollingText(text, value: value).font(.subheadline.weight(.semibold)).foregroundStyle(Design.accent)
                        .padding(.horizontal, 12).frame(minHeight: 32).background(Design.accent.opacity(0.14), in: Capsule())
                        .frame(minHeight: Design.Size.touch).contentShape(Rectangle())
                }
                .buttonStyle(.press).shake(corrected)
                .accessibilityLabel(title + ", " + text).accessibilityHint(hint).accessibilityIdentifier(id)
            }
        }
        .motion(Design.Motion.quick, value: typing).motion(Design.Motion.quick, value: corrected > 0)
        .onChange(of: focused) { _, now in if !now, typing { accept() } }
        .task(id: corrected) {
            guard corrected > 0 else { return }
            do { try await Task.sleep(for: .seconds(2.4)) } catch { return }
            corrected = 0
        }
    }
    private func accept() {
        guard typing else { return }
        typing = false
        guard let number = Double(input.replacingOccurrences(of: ",", with: ".").filter { $0.isNumber || $0 == "." || $0 == "-" }) else { return }
        let wanted = number / unit, next = min(range.upperBound, max(range.lowerBound, wanted))
        if next != wanted { corrected += 1; Haptics.warning(); UIAccessibility.post(notification: .announcement, argument: "Between " + bounds) }
        guard next != value else { return }
        editing(true); Design.Motion.run { value = next }; editing(false)
    }
}
