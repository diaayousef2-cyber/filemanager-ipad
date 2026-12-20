import SwiftUI
import FileManagerCore

/// Numeric keypad for the private library's 4–6 digit passcode.
///
/// - No system keyboard, so nothing is learned by QuickType or offered by AutoFill.
/// - Keys are 80 pt, smaller where the screen is short (see `PasscodeLayout`); a hardware
///   keyboard's digits, Delete and Return work too.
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
    /// The keys' diameter.
    var key: CGFloat = 80
    var onBiometric: () -> Void = {}
    let onSubmit: () -> Void

    @State private var order: [Int] = Array(1...9) + [0]
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Every height the pad takes beyond `factor` times its key size: the dots and the submit button.
    static let fixedHeight: CGFloat = 16 + 50
    /// Four rows of keys, the gaps between them, and the gaps around the grid, in key sizes.
    static let factor: CGFloat = 4 + 3 * 0.2 + 2 * 0.35
    /// The largest key, from 80 down to 52 points, for which the pad fits in `height`.
    static func keySize(fitting height: CGFloat) -> CGFloat { min(80, max(52, ((height - fixedHeight) / factor).rounded(.down))) }

    var body: some View {
        VStack(spacing: key * 0.35) {
            dots
            Grid(horizontalSpacing: key * 0.275, verticalSpacing: key * 0.2) {
                ForEach(0..<3, id: \.self) { row in
                    GridRow { ForEach(order[(row * 3)..<(row * 3 + 3)], id: \.self) { digitKey($0) } }
                }
                GridRow {
                    leftKey
                    digitKey(order[9])
                    deleteKey
                }
            }
            Button(action: submit) {
                Text(submitTitle).font(.headline).frame(minWidth: 180, minHeight: min(50, max(44, key * 0.625)))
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

    private var deleteKey: some View {
        Button(action: deleteLast) {
            Image(systemName: "delete.left").font(.title2).frame(width: key, height: key).contentShape(Circle())
        }
        .buttonStyle(.plain).foregroundStyle(.primary)
        .disabled(digits.isEmpty || disabled).opacity(digits.isEmpty ? 0.35 : 1)
        .accessibilityLabel("Delete").accessibilityIdentifier("passcode.delete")
        .hoverEffect(.highlight)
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
                .font(.system(size: (key * 0.425).rounded(), weight: .regular, design: .rounded))
                .frame(width: key, height: key)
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
                    .font(.title).frame(width: key, height: key).contentShape(Circle())
            }
            .buttonStyle(.plain).foregroundStyle(Design.accent)
            .disabled(disabled)
            .accessibilityLabel(biometric == .touchID ? "Use Touch ID" : "Use Face ID")
            .accessibilityIdentifier("passcode.biometric")
            .hoverEffect(.highlight)
        } else {
            Color.clear.frame(width: key, height: key).accessibilityHidden(true)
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

/// A passcode screen that never scrolls, at every iPad size and orientation and above the keyboard: it
/// gets the height left to it, the keys shrink to fit (`PasscodePad.keySize`), the screen turns compact
/// (no large symbol, tighter spacing) where they would get small, and anything that still does not fit, such as
/// very large text, scales down as a whole.
struct PasscodeLayout<Content: View>: View {
    /// Height the rest of the screen takes beside the pad, normal and compact.
    var reserved: (regular: CGFloat, compact: CGFloat) = (300, 150)
    @ViewBuilder let content: (_ key: CGFloat, _ compact: Bool) -> Content
    @State private var natural: CGFloat = 0

    var body: some View {
        GeometryReader { geometry in
            let height = geometry.size.height
            // Compact once the full screen would leave the keys smaller than 64 points.
            let compact = PasscodePad.keySize(fitting: height - reserved.regular) < 64
            let key = PasscodePad.keySize(fitting: height - (compact ? reserved.compact : reserved.regular))
            content(key, compact)
                .frame(maxWidth: .infinity)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { natural = $0 }
                .scaleEffect(natural > height && height > 0 ? height / natural : 1)
                .frame(width: geometry.size.width, height: height)
        }
    }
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
