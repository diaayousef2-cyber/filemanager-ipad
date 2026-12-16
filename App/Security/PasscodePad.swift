import SwiftUI
import FileManagerCore

/// Numeric keypad for the private library's 4–6 digit passcode.
///
/// - No system keyboard, so nothing is learned by QuickType or offered by AutoFill.
/// - Keys are 80 pt; a hardware keyboard's digits, Delete and Return work too.
/// - Six slots fill as digits are typed. Six digits submit at once; four or five submit
///   with Open or Return.
/// - VoiceOver reads key labels and how many digits are entered, never the digits.
struct PasscodePad: View {
    @Binding var digits: String
    var submitTitle = "Open"
    /// Optional shuffled digit layout against smudge attacks.
    var shuffled = false
    var biometric: BiometricKind = .none
    var disabled = false
    /// Increments on every rejected passcode; the dots shake and the pad vibrates.
    var failures = 0
    var onBiometric: () -> Void = {}
    let onSubmit: () -> Void

    @State private var order: [Int] = Array(1...9) + [0]
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let columns = Array(repeating: GridItem(.fixed(80), spacing: 22), count: 3)

    var body: some View {
        VStack(spacing: 28) {
            dots
            LazyVGrid(columns: columns, spacing: 16) {
                ForEach(order.prefix(9), id: \.self) { digitKey($0) }
                leftKey
                digitKey(order[9])
                Button(action: deleteLast) {
                    Image(systemName: "delete.left").font(.title2).frame(width: 80, height: 80).contentShape(Circle())
                }
                .buttonStyle(.plain).foregroundStyle(.primary)
                .disabled(digits.isEmpty || disabled).opacity(digits.isEmpty ? 0.35 : 1)
                .accessibilityLabel("Delete").accessibilityIdentifier("passcode.delete")
                .hoverEffect(.highlight)
            }
            Button(action: submit) {
                Text(submitTitle).font(.headline).frame(minWidth: 180, minHeight: 50)
            }
            .buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
            .disabled(!canSubmit)
            .opacity(digits.count >= Passcode.lengths.lowerBound ? 1 : 0)
            .accessibilityHidden(digits.count < Passcode.lengths.lowerBound)
            .accessibilityIdentifier("passcode.submit")
        }
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(phases: .down) { press in
            if let character = press.characters.first, character.isASCII, let value = character.wholeNumberValue { type(value); return .handled }
            if press.key == .delete { deleteLast(); return .handled }
            if press.key == .return { submit(); return .handled }
            return .ignored
        }
        .onAppear {
            focused = true
            if shuffled { order = Array(0...9).shuffled() }
        }
        .sensoryFeedback(.error, trigger: failures)
        .sensoryFeedback(.selection, trigger: digits.count)
    }

    private var canSubmit: Bool { !disabled && Passcode.lengths.contains(digits.count) }

    private var dots: some View {
        HStack(spacing: 18) {
            ForEach(0..<Passcode.lengths.upperBound, id: \.self) { index in
                Circle()
                    .strokeBorder(failures > 0 && digits.isEmpty && reduceMotion ? Color.red : Color.primary.opacity(index < Passcode.lengths.lowerBound ? 0.7 : 0.35), lineWidth: 1.5)
                    .background(Circle().fill(index < digits.count ? Color.primary : Color.clear))
                    .frame(width: 16, height: 16)
            }
        }
        .modifier(Shake(amount: reduceMotion ? 0 : 12, phase: CGFloat(failures)))
        .animation(reduceMotion ? nil : .linear(duration: 0.4), value: failures)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(digits.isEmpty ? "No digits entered" : "\(digits.count) of 4 to 6 digits entered")
        .accessibilityIdentifier("passcode.dots")
    }

    private func digitKey(_ value: Int) -> some View {
        Button { type(value) } label: {
            Text(String(value))
                .font(.system(size: 34, weight: .regular, design: .rounded))
                .frame(width: 80, height: 80)
                .background(Circle().fill(Color.primary.opacity(0.08)))
                .contentShape(Circle())
        }
        .buttonStyle(PadKeyStyle())
        .disabled(disabled)
        .accessibilityLabel(String(value))
        .accessibilityIdentifier("passcode.key.\(value)")
        .hoverEffect(.highlight)
    }

    @ViewBuilder private var leftKey: some View {
        if biometric != .none {
            Button(action: onBiometric) {
                Image(systemName: biometric == .touchID ? "touchid" : (biometric == .opticID ? "opticid" : "faceid"))
                    .font(.title).frame(width: 80, height: 80).contentShape(Circle())
            }
            .buttonStyle(.plain).foregroundStyle(Design.accent)
            .disabled(disabled)
            .accessibilityLabel(biometric == .touchID ? "Use Touch ID" : "Use Face ID")
            .accessibilityIdentifier("passcode.biometric")
            .hoverEffect(.highlight)
        } else {
            Color.clear.frame(width: 80, height: 80).accessibilityHidden(true)
        }
    }

    private func type(_ value: Int) {
        guard !disabled, digits.count < Passcode.lengths.upperBound else { return }
        digits.append(Character(String(value)))
        if digits.count == Passcode.lengths.upperBound { onSubmit() }
    }
    private func deleteLast() { if !digits.isEmpty, !disabled { digits.removeLast() } }
    private func submit() { if canSubmit { onSubmit() } }
}

/// Keys darken while pressed, like the system passcode screen.
private struct PadKeyStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.primary)
            .background(Circle().fill(Color.primary.opacity(configuration.isPressed ? 0.18 : 0)))
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .animation(.spring(response: 0.18, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

/// Horizontal shake that plays once each time `phase` grows by one.
private struct Shake: GeometryEffect {
    var amount: CGFloat
    var phase: CGFloat
    var animatableData: CGFloat { get { phase } set { phase = newValue } }
    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(translationX: amount * sin(phase * .pi * 6), y: 0))
    }
}
