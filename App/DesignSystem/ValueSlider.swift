import SwiftUI
import UIKit

/// A named slider with its value, and a reset button once the value is not the usual one.
/// With `typed`, a tap on the number lets one type it, also beyond the slider's own range: the slider then stands at its end.
/// Where the number shown is not a multiple of the value, `typing` says how to read and set it.
/// Works as a row of a form and in a card. `format` shows the value; `editing` tells when a drag starts and ends.
struct ValueSlider: View {
    private let title: String
    @Binding private var value: Double
    private let range: ClosedRange<Double>
    private let step: Double?
    private let usual: Double?
    private let typing: TypedValue?
    private let low: String?
    private let high: String?
    private let id: String?
    private let format: (Double) -> String
    private let editing: (Bool) -> Void

    /// - Parameters:
    ///   - usual: the value the reset button goes back to; nil for none.
    ///   - typed: the values that can be typed; the number typed is `unit` times the value: 100 for percent.
    ///   - low, high: symbols at the ends.
    init(_ title: String, value: Binding<Double>, in range: ClosedRange<Double>, step: Double? = nil, usual: Double? = nil, typed: ClosedRange<Double>? = nil, unit: Double = 1, typing: TypedValue? = nil, low: String? = nil, high: String? = nil,
         id: String? = nil, format: @escaping (Double) -> String = { $0.formatted(.number.precision(.fractionLength(0...2))) }, editing: @escaping (Bool) -> Void = { _ in }) {
        self.title = title; _value = value; self.range = range; self.step = step; self.usual = usual; self.low = low; self.high = high
        self.typing = typing ?? typed.map { typed in
            TypedValue(range: typed.lowerBound * unit...typed.upperBound * unit, whole: unit == 1 && step.map { $0 == $0.rounded() } == true, get: { value.wrappedValue * unit }, set: { value.wrappedValue = $0 / unit })
        }
        self.id = id; self.format = format; self.editing = editing
    }

    private var changed: Bool { usual.map { abs($0 - value) > (step ?? (range.upperBound - range.lowerBound) / 1000) / 2 } ?? false }

    var body: some View {
        VStack(alignment: .leading, spacing: Design.Space.xs) {
            HStack(spacing: Design.Space.s) {
                Text(title).accessibilityHidden(true)
                Spacer(minLength: Design.Space.s)
                if changed {
                    Button(action: reset) { Image(systemName: "arrow.counterclockwise").font(.footnote.weight(.semibold)).frame(width: Design.Size.touch, height: Design.Size.touch).contentShape(Rectangle()) }
                        .buttonStyle(.press).foregroundStyle(Design.accent)
                        .accessibilityLabel("Reset " + title).accessibilityIdentifier((id ?? title) + ".reset")
                        .arrives(scale: 0.5)
                }
                if let typing { TypedNumber(title: title, number: typing, text: format(value), rolling: value, id: (id ?? title) + ".number", editing: editing) }
                else { RollingText(format(value), value: value).foregroundStyle(.secondary).accessibilityHidden(true) }
            }
            .frame(minHeight: Design.Size.touch)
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

/// How the number of a slider is typed: its range, and what it reads and sets, all as they are shown.
struct TypedValue {
    let range: ClosedRange<Double>
    /// Only whole numbers.
    var whole = false
    let get: () -> Double
    let set: (Double) -> Void
}

/// The number of a slider: a tap turns it into a field. Return or a tap elsewhere takes what was typed; a number out
/// of range is brought into it, and says so for a moment.
private struct TypedNumber: View {
    let title: String
    let number: TypedValue
    let text: String
    /// The slider's value, which says which way the digits roll.
    let rolling: Double
    let id: String
    let editing: (Bool) -> Void
    @State private var typing = false
    @State private var input = ""
    @State private var corrected = 0
    @FocusState private var focused: Bool

    private func shown(_ number: Double) -> String { number.formatted(.number.precision(.fractionLength(0...2)).grouping(.never)) }
    private var hint: String { "Type a number, " + bounds }
    private var bounds: String { shown(number.range.lowerBound) + " – " + shown(number.range.upperBound) }

    var body: some View {
        HStack(spacing: Design.Space.s) {
            if typing || corrected > 0 { Text(bounds).font(.footnote).foregroundStyle(corrected > 0 ? Design.warning : Color.secondary).transition(.opacity) }
            if typing {
                // The number there is stands behind what is typed, so that nothing has to be deleted first.
                TextField(title, text: $input, prompt: Text(shown(number.get()))).keyboardType(number.range.lowerBound < 0 ? .numbersAndPunctuation : number.whole ? .numberPad : .decimalPad).multilineTextAlignment(.trailing).monospacedDigit()
                    .focused($focused).submitLabel(.done).onSubmit(accept).onAppear { focused = true }
                    .frame(width: 74).padding(.horizontal, 10).frame(minHeight: 34)
                    .background(Design.fill, in: Capsule()).overlay { Capsule().strokeBorder(Design.accent, lineWidth: 2) }
                    .background { TouchElsewhere(act: accept) }
                    .accessibilityIdentifier(id)
            } else {
                Button { input = ""; typing = true } label: {
                    RollingText(text, value: rolling).font(.subheadline.weight(.semibold)).foregroundStyle(Design.accent)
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
        guard !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard let wanted = SliderNumberInput.parse(input, whole: number.whole) else {
            corrected += 1; Haptics.warning()
            UIAccessibility.post(notification: .announcement, argument: (number.whole ? "Enter a whole number between " : "Enter a number between ") + bounds)
            return
        }
        let next = min(number.range.upperBound, max(number.range.lowerBound, wanted))
        if abs(next - wanted) > 1e-9 { corrected += 1; Haptics.warning(); UIAccessibility.post(notification: .announcement, argument: "Between " + bounds) }
        guard abs(next - number.get()) > 1e-9 else { return }
        editing(true); Design.Motion.run { number.set(next) }; editing(false)
    }
}

/// Tells of a touch anywhere in the window outside this view, as it begins; the touch still does what it does. So a
/// tap on Save takes the typed number along.
private struct TouchElsewhere: UIViewRepresentable {
    let act: () -> Void
    func makeUIView(context: Context) -> Watcher { let view = Watcher(); view.act = act; return view }
    func updateUIView(_ view: Watcher, context: Context) { view.act = act }
    static func dismantleUIView(_ view: Watcher, coordinator: ()) { view.stop() }

    final class Watcher: UIView, UIGestureRecognizerDelegate {
        var act: () -> Void = {}
        private lazy var press: UILongPressGestureRecognizer = {
            let press = UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
            press.minimumPressDuration = 0; press.cancelsTouchesInView = false; press.delegate = self
            return press
        }()
        override func didMoveToWindow() {
            super.didMoveToWindow()
            stop(); window?.addGestureRecognizer(press)
        }
        func stop() { press.view?.removeGestureRecognizer(press) }
        @objc private func pressed(_ press: UILongPressGestureRecognizer) { if press.state == .began { act() } }
        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool { !bounds.contains(touch.location(in: self)) }
        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
}
