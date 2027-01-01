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
    @State private var corrected = 0

    private func shown(_ number: Double) -> String { number.formatted(.number.precision(.fractionLength(0...2)).grouping(.never)) }
    private var hint: String { "Type a number, " + bounds }
    private var bounds: String { shown(number.range.lowerBound) + " – " + shown(number.range.upperBound) }

    var body: some View {
        HStack(spacing: Design.Space.s) {
            if typing || corrected > 0 { Text(bounds).font(.footnote).foregroundStyle(corrected > 0 ? Design.warning : Color.secondary).transition(.opacity) }
            if typing {
                // The number there is stands behind what is typed, so that nothing has to be deleted first.
                SliderNumberField(title: title, id: id, placeholder: shown(number.get()),
                                  accept: accept, ended: { typing = false })
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: 94).frame(minHeight: 34)
                    .background(Design.fill, in: Capsule()).overlay { Capsule().strokeBorder(Design.accent, lineWidth: 2) }
            } else {
                Button { typing = true } label: {
                    RollingText(text, value: rolling).font(.subheadline.weight(.semibold)).foregroundStyle(Design.accent)
                        .padding(.horizontal, 12).frame(minHeight: 32).background(Design.accent.opacity(0.14), in: Capsule())
                        .frame(minHeight: Design.Size.touch).contentShape(Rectangle())
                }
                .buttonStyle(.press).shake(corrected)
                .accessibilityLabel(title + ", " + text).accessibilityHint(hint).accessibilityIdentifier(id)
            }
        }
        .motion(Design.Motion.quick, value: typing).motion(Design.Motion.quick, value: corrected > 0)
        .task(id: corrected) {
            guard corrected > 0 else { return }
            do { try await Task.sleep(for: .seconds(2.4)) } catch { return }
            corrected = 0
        }
    }
    private func accept(_ input: String) {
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

/// An outside tap (including Save) consumes the value immediately. Removing a focused text field during
/// that same UIKit focus traversal can abort the app, so committing and removing it are separate events.
private struct SliderNumberField: UIViewRepresentable {
    let title: String, id: String, placeholder: String
    let accept: (String) -> Void
    let ended: () -> Void

    func makeUIView(context: Context) -> Editor {
        let editor = Editor(frame: .zero), field = editor.field
        field.delegate = field
        field.font = UIFontMetrics(forTextStyle: .body).scaledFont(for: .monospacedDigitSystemFont(ofSize: 17, weight: .regular))
        field.adjustsFontForContentSizeCategory = true
        // On iPad the specialized number/decimal pads can open as a system popover. Its first outside
        // tap dismisses only the popover, never reaching the editor's window. The standard numeric
        // keyboard includes Done and keeps the signed/decimal input path; the parser enforces whole numbers.
        field.keyboardType = .numbersAndPunctuation
        field.returnKeyType = .done
        return editor
    }
    func updateUIView(_ editor: Editor, context: Context) {
        let field = editor.field
        field.accept = accept; field.ended = ended
        field.accessibilityIdentifier = id; field.accessibilityLabel = title
        field.placeholder = placeholder
        field.textAlignment = context.environment.layoutDirection == .rightToLeft ? .left : .right
    }
    static func dismantleUIView(_ editor: Editor, coordinator: ()) { editor.detach() }

    /// The outside-touch watcher belongs to a plain view whose bounds include the entire capsule.
    /// The text field must not double as a delegate for the window's gesture recognizer: UIKit
    /// handles its own text selection and editing gestures independently.
    final class Editor: UIView, UIGestureRecognizerDelegate {
        let field = Field()
        private lazy var press: UILongPressGestureRecognizer = {
            let press = UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
            press.minimumPressDuration = 0; press.cancelsTouchesInView = false
            press.delaysTouchesBegan = false; press.delaysTouchesEnded = false; press.delegate = self
            return press
        }()
        override init(frame: CGRect) {
            super.init(frame: frame)
            isAccessibilityElement = false
            addSubview(field); field.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
                field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
                field.centerYAnchor.constraint(equalTo: centerYAnchor),
                field.topAnchor.constraint(greaterThanOrEqualTo: topAnchor),
                field.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor)
            ])
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
        override var intrinsicContentSize: CGSize { CGSize(width: 94, height: max(34, field.intrinsicContentSize.height)) }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            press.view?.removeGestureRecognizer(press)
            guard let window, field.isEditingNumber else { return }
            window.addGestureRecognizer(press)
            field.requestFocus()
        }
        func detach() {
            press.view?.removeGestureRecognizer(press)
            press.removeTarget(self, action: #selector(pressed(_:))); press.delegate = nil
            field.detach()
        }
        @objc private func pressed(_ press: UILongPressGestureRecognizer) { if press.state == .began { field.finish(resign: true) } }
        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool { !bounds.contains(touch.location(in: self)) }
        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }

    final class Field: UITextField, UITextFieldDelegate {
        var accept: ((String) -> Void)?, ended: (() -> Void)?
        private enum Phase { case editing, committed, waitingToClose, closed }
        private var phase: Phase = .editing
        private var requestedFocus = false
        var isEditingNumber: Bool { phase == .editing }
        func requestFocus() {
            guard !requestedFocus else { return }
            requestedFocus = true
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil, self.phase == .editing else { return }
                self.becomeFirstResponder()
            }
        }
        func detach() {
            phase = .closed; accept = nil; ended = nil; delegate = nil
        }
        func finish(resign: Bool) {
            if phase == .editing {
                phase = .committed
                let input = text ?? "", action = accept
                if resign, isFirstResponder { resignFirstResponder() }
                action?(input)
            } else if phase == .committed, resign, isFirstResponder {
                // A later real user action may retry a refused resignation, never the value commit.
                resignFirstResponder()
            }
            guard phase == .committed else { return }
            phase = .waitingToClose
            // A native editing-did-end can be delivered inside resignFirstResponder. Do not let
            // SwiftUI remove this field until the focus update has unwound and UIKit has released it.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.phase == .waitingToClose else { return }
                guard !self.isFirstResponder else { self.phase = .committed; return }
                self.phase = .closed
                self.ended?()
            }
        }
        func textFieldShouldReturn(_ textField: UITextField) -> Bool { finish(resign: true); return false }
        func textFieldDidEndEditing(_ textField: UITextField) { finish(resign: false) }
    }
}
