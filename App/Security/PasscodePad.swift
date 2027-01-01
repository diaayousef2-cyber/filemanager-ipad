import SwiftUI
import FileManagerCore

/// The keypad of every passcode screen.
///
/// - No system keyboard, so nothing is learned by QuickType or offered by AutoFill. A hardware keyboard's
///   digits, Delete and Return work too.
/// - New passcodes have 4 to 6 digits. The sixth digit submits by itself; shorter ones submit with the
///   button or Return. Libraries made while longer passcodes were offered still open: see `PasscodeEntry`.
/// - VoiceOver reads the keys and how many digits are entered, never the digits.
struct PasscodePad: View {
    @Binding var digits: String
    var submitTitle = "Open"
    /// The digits that can be typed, and the count that submits at once.
    var entry = PasscodeEntry.choosing
    /// Digits in new places each time, against smudges.
    var shuffled = false
    var biometric = BiometricKind.none
    var disabled = false
    /// Counts rejected passcodes: the dots shake at each.
    var failures = 0
    /// Accepted: the dots light up while the library opens.
    var succeeded = false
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
            GlassEffectContainer(spacing: 4) {
                Grid(horizontalSpacing: key * 0.275, verticalSpacing: key * 0.2) {
                    ForEach(0..<3, id: \.self) { row in
                        GridRow { ForEach(order[(row * 3)..<(row * 3 + 3)], id: \.self) { digitKey($0) } }
                    }
                    GridRow {
                        biometricKey
                        digitKey(order[9])
                        deleteKey
                    }
                }
            }
            .opacity(succeeded ? 0.35 : 1)
            submitButton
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
        // The next step of the same screen asks for new digits: new places again.
        .onChange(of: submitTitle) { _, _ in if shuffled { Design.Motion.run { order = Array(0...9).shuffled() } } }
        // An alert or picker took the focus away: the keyboard's digits reach the pad again.
        .onChange(of: disabled) { _, now in if !now { focused = true } }
        .motion(Design.Motion.quick, value: digits.count)
        .motion(Design.Motion.pop, value: succeeded)
        .sensoryFeedback(.error, trigger: failures)
        .sensoryFeedback(.selection, trigger: digits.count)
        .sensoryFeedback(.success, trigger: succeeded) { _, now in now }
    }

    // MARK: Dots

    /// Keep even the 16-digit legacy entry inside the width of the keys, in a narrow window.
    static func dotMetrics(_ places: Int, key: CGFloat) -> (diameter: CGFloat, gap: CGFloat) {
        let width = key * (3 + 2 * 0.275), count = CGFloat(max(1, places)), gaps = max(0, count - 1)
        let gap = min(14, max(4, (width - 13 * count) / max(1, gaps)))
        return (min(13, max(1, (width - gap * gaps) / count)), gap)
    }

    private var dots: some View {
        // Six places, whatever the passcode's length: the screen says nothing about it.
        let places = max(PasscodeEntry.newLengths.upperBound, digits.count), rejected = failures > 0 && digits.isEmpty
        let far: CGFloat = reduceMotion ? 0 : 16
        let metrics = Self.dotMetrics(places, key: key)
        return HStack(spacing: metrics.gap) {
            ForEach(0..<places, id: \.self) { index in
                let filled = succeeded || index < digits.count
                Circle()
                    .fill(filled ? (succeeded ? Design.accent : Color.primary) : Color.clear)
                    .overlay { Circle().strokeBorder(rejected ? Design.danger : succeeded ? Design.accent : Color.primary.opacity(0.55), lineWidth: 1.5) }
                    .frame(width: metrics.diameter, height: metrics.diameter)
                    .scaleEffect(filled ? 1 : 0.85)
                    .motion(Design.Motion.pop.delay(succeeded ? Double(index) * Design.Motion.step : 0), value: filled)
                    .transition(.opacity)
            }
        }
        .frame(height: 16)
        .keyframeAnimator(initialValue: CGFloat.zero, trigger: failures) { view, x in view.offset(x: x) } keyframes: { _ in
            KeyframeTrack {
                CubicKeyframe(-far, duration: 0.07)
                CubicKeyframe(far, duration: 0.09)
                CubicKeyframe(-far * 0.6, duration: 0.08)
                CubicKeyframe(far * 0.4, duration: 0.08)
                SpringKeyframe(0, duration: 0.3, spring: Design.Motion.Curve.quick.spring)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(digits.isEmpty ? "No digits entered" : digits.count == 1 ? "1 digit entered" : "\(digits.count) digits entered")
        .accessibilityIdentifier("passcode.dots")
    }

    // MARK: Keys

    private func digitKey(_ value: Int) -> some View {
        Button { type(value) } label: {
            Text(String(value))
                .font(.system(size: (key * 0.425).rounded(), weight: .regular, design: .rounded))
                .foregroundStyle(.primary)
                .frame(width: key, height: key)
                .contentShape(Circle())
                .floatingGlass(in: Circle(), interactive: true)
        }
        .buttonStyle(PressStyle(scale: 0.93))
        .disabled(disabled)
        .contentShape(.hoverEffect, Circle()).hoverEffect(.highlight)
        .accessibilityLabel(String(value))
        .accessibilityIdentifier("passcode.key.\(value)")
    }
    private var deleteKey: some View {
        sideKey("Delete", symbol: "delete.left", action: deleteLast)
            .disabled(digits.isEmpty || disabled)
            .accessibilityIdentifier("passcode.delete")
    }
    @ViewBuilder private var biometricKey: some View {
        if biometric != .none {
            sideKey("Use " + biometric.name, symbol: biometric.symbol, tint: Design.accent, action: onBiometric)
                .disabled(disabled)
                .accessibilityIdentifier("passcode.biometric")
        } else {
            Color.clear.frame(width: key, height: key).accessibilityHidden(true)
        }
    }
    private func sideKey(_ title: String, symbol: String, tint: Color = .primary, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.title2).foregroundStyle(tint).frame(width: key, height: key).contentShape(Circle())
        }
        .buttonStyle(.press)
        .contentShape(.hoverEffect, Circle()).hoverEffect(.highlight)
        .accessibilityLabel(title)
    }
    private var submitButton: some View {
        let ready = digits.count >= PasscodeEntry.newLengths.lowerBound
        return Button(action: submit) { Text(submitTitle).font(.headline).frame(minWidth: 160, minHeight: min(36, max(30, key * 0.45))) }
            .primaryAction()
            .disabled(!canSubmit)
            .opacity(ready && !succeeded ? 1 : 0)
            .scaleEffect(ready || reduceMotion ? 1 : 0.9)
            .accessibilityHidden(!ready)
            .accessibilityIdentifier("passcode.submit")
    }

    // MARK: Typing

    private var canSubmit: Bool { !disabled && entry.accepts(digits.count) }
    private func type(_ value: Int) {
        guard !disabled, digits.count < entry.maximum else { return }
        digits.append(Character(String(value)))
        if digits.count == entry.submitsAt || digits.count == entry.maximum { onSubmit() }
    }
    private func deleteLast() { if !digits.isEmpty, !disabled { digits.removeLast() } }
    private func submit() { if canSubmit { onSubmit() } }
}

/// How many digits a passcode screen takes, and when it goes ahead by itself.
///
/// New passcodes have at most six digits, so the sixth submits. An older library may have a longer one: the
/// first automatic attempt is then refused, the screen waits for the button from there on, and once such a
/// passcode has opened a library no screen submits early again.
struct PasscodeEntry: Equatable {
    static let newLengths = Passcode.lengths.lowerBound...min(6, Passcode.lengths.upperBound)
    private static let manualKey = "keypadWaitsForButton"

    var maximum: Int
    var submitsAt: Int?

    func accepts(_ count: Int) -> Bool { count >= Passcode.lengths.lowerBound && count <= maximum }

    static let choosing = PasscodeEntry(maximum: newLengths.upperBound, submitsAt: newLengths.upperBound)
    /// For a passcode that exists. `refused`: an attempt on this screen was already wrong.
    static func existing(refused: Bool, defaults: UserDefaults = .standard) -> PasscodeEntry {
        PasscodeEntry(maximum: Passcode.lengths.upperBound, submitsAt: refused || defaults.bool(forKey: manualKey) ? nil : newLengths.upperBound)
    }
    static func accepted(digits count: Int, defaults: UserDefaults = .standard) {
        if count > newLengths.upperBound, !defaults.bool(forKey: manualKey) { defaults.set(true, forKey: manualKey) }
    }
}

extension BiometricKind {
    var name: String { switch self { case .touchID: "Touch ID"; case .opticID: "Optic ID"; default: "Face ID" } }
    var symbol: String { switch self { case .touchID: "touchid"; case .opticID: "opticid"; default: "faceid" } }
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

/// Behind the passcode screens: the canvas with a breath of the accent, never the content underneath.
struct PasscodeBackdrop: View {
    var lit = false
    var body: some View {
        ZStack {
            PageBackground()
            RadialGradient(colors: [Design.accent.opacity(lit ? 0.45 : 0.18), .clear], center: UnitPoint(x: 0.5, y: 0.2), startRadius: 0, endRadius: lit ? 900 : 560)
        }
        .ignoresSafeArea()
        .motion(Design.Motion.progress, value: lit)
        .accessibilityHidden(true)
    }
}
