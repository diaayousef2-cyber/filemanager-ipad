import GameController
import SwiftUI

/// A keyboard shortcut's keys beside the thing they do, shown only while a keyboard is attached.
/// Menus show their shortcuts themselves; use this in palettes, empty states and bars.
struct KeyHint: View {
    private let key: KeyEquivalent
    private let modifiers: EventModifiers
    @State private var attached = HardwareKeyboard.attached

    init(_ key: KeyEquivalent, _ modifiers: EventModifiers = .command) { self.key = key; self.modifiers = modifiers }
    var body: some View {
        ZStack {
            if attached {
                Text(Self.text(key, modifiers)).font(.footnote.weight(.medium).monospaced()).foregroundStyle(.secondary)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(Design.fill, in: .rounded(Design.Radius.small))
                    .transition(.opacity)
            }
        }
        .accessibilityHidden(true)
        .onReceive(NotificationCenter.default.publisher(for: .GCKeyboardDidConnect)) { _ in attached = true }
        .onReceive(NotificationCenter.default.publisher(for: .GCKeyboardDidDisconnect)) { _ in attached = HardwareKeyboard.attached }
    }
    static func text(_ key: KeyEquivalent, _ modifiers: EventModifiers) -> String {
        var text = ""
        if modifiers.contains(.control) { text += "⌃" }
        if modifiers.contains(.option) { text += "⌥" }
        if modifiers.contains(.shift) { text += "⇧" }
        if modifiers.contains(.command) { text += "⌘" }
        let named: [(KeyEquivalent, String)] = [(.return, "↩"), (.escape, "⎋"), (.delete, "⌫"), (.space, "␣"), (.tab, "⇥"),
                                                (.leftArrow, "←"), (.rightArrow, "→"), (.upArrow, "↑"), (.downArrow, "↓")]
        return text + (named.first { $0.0.character == key.character }?.1 ?? String(key.character).uppercased())
    }
}

enum HardwareKeyboard {
    static var attached: Bool { GCKeyboard.coalesced != nil }
}

extension View {
    /// The pointer's highlight or lift, in the shape of the control.
    func hovers(_ effect: HoverEffect = .highlight, radius: CGFloat = Design.Radius.control) -> some View {
        contentShape(.hoverEffect, .rounded(radius)).hoverEffect(effect)
    }
    /// Escape leaves a panel. The key press reaches it from a field that is being typed in; the shortcut works when nothing has
    /// the keyboard.
    func leavesOnEscape(enabled: Bool = true, _ leave: @escaping () -> Void) -> some View {
        shortcut("Close", .escape, [], enabled: enabled, action: leave)
            .onKeyPress(.escape) { guard enabled else { return .ignored }; leave(); return .handled }
    }
    /// A command for the keyboard with no button on screen.
    func shortcut(_ title: String, _ key: KeyEquivalent, _ modifiers: EventModifiers = .command, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        background {
            Button(title, action: action).keyboardShortcut(key, modifiers: modifiers).disabled(!enabled)
                .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
        }
    }
}
