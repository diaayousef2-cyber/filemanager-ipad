import SwiftUI
import Observation

enum AppearanceMode: String, CaseIterable, Identifiable, Sendable {
    case system, light, dark
    var id: String { rawValue }
    var title: String { switch self { case .system: "Automatic"; case .light: "Light"; case .dark: "Dark" } }
    var symbol: String { switch self { case .system: "circle.lefthalf.filled"; case .light: "sun.max"; case .dark: "moon" } }
    var style: UIUserInterfaceStyle { switch self { case .system: .unspecified; case .light: .light; case .dark: .dark } }
}

enum AccentChoice: String, CaseIterable, Identifiable, Sendable {
    case indigo, blue, teal, green, orange, pink, purple, graphite
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var uiColor: UIColor {
        switch self {
        case .indigo: Self.colors.indigo
        case .blue: Self.colors.blue
        case .teal: Self.colors.teal
        case .green: Self.colors.green
        case .orange: Self.colors.orange
        case .pink: Self.colors.pink
        case .purple: Self.colors.purple
        case .graphite: Self.colors.graphite
        }
    }
    var color: Color { Color(uiColor: uiColor) }
    /// Made once: rows read the accent as they draw.
    private struct Colors: @unchecked Sendable {
        let indigo = Design.Palette.indigo.uiColor, blue = Design.Palette.blue.uiColor, teal = Design.Palette.teal.uiColor, green = Design.Palette.green.uiColor
        let orange = Design.Palette.orange.uiColor, pink = Design.Palette.pink.uiColor, purple = Design.Palette.purple.uiColor, graphite = Design.Palette.graphite.uiColor
    }
    private static let colors = Colors()
}

/// Light or dark, the accent and the background. Observable from any thread, so `Design.accent` stays an ordinary
/// value everywhere while the views that read it still redraw when it changes.
final class AppearanceStore: Observable, @unchecked Sendable {
    static let shared = AppearanceStore(defaults: .standard)
    static let modeKey = "appearanceMode", accentKey = "appearanceAccent", backgroundKey = "appearanceBackground"

    private let registrar = ObservationRegistrar()
    private let lock = NSLock()
    private let defaults: UserDefaults
    private var storedMode: AppearanceMode
    private var storedAccent: AccentChoice
    private var storedBackground: AppBackground

    init(defaults: UserDefaults) {
        self.defaults = defaults
        storedMode = defaults.string(forKey: Self.modeKey).flatMap(AppearanceMode.init(rawValue:)) ?? .system
        storedAccent = defaults.string(forKey: Self.accentKey).flatMap(AccentChoice.init(rawValue:)) ?? .indigo
        storedBackground = defaults.string(forKey: Self.backgroundKey).flatMap(AppBackground.init(rawValue:)) ?? .standard
    }

    var mode: AppearanceMode {
        get { registrar.access(self, keyPath: \.mode); return lock.withLock { storedMode } }
        set {
            guard lock.withLock({ storedMode }) != newValue else { return }
            registrar.withMutation(of: self, keyPath: \.mode) { lock.withLock { storedMode = newValue } }
            defaults.set(newValue.rawValue, forKey: Self.modeKey)
        }
    }
    var accent: AccentChoice {
        get { registrar.access(self, keyPath: \.accent); return lock.withLock { storedAccent } }
        set {
            guard lock.withLock({ storedAccent }) != newValue else { return }
            registrar.withMutation(of: self, keyPath: \.accent) { lock.withLock { storedAccent = newValue } }
            defaults.set(newValue.rawValue, forKey: Self.accentKey)
        }
    }
    var background: AppBackground {
        get { registrar.access(self, keyPath: \.background); return lock.withLock { storedBackground } }
        set {
            guard lock.withLock({ storedBackground }) != newValue else { return }
            registrar.withMutation(of: self, keyPath: \.background) { lock.withLock { storedBackground = newValue } }
            defaults.set(newValue.rawValue, forKey: Self.backgroundKey)
        }
    }

    /// Dresses a window of the app's own. Applied to the window rather than with `preferredColorScheme`,
    /// so sheets, menus and alerts follow, and going back to Automatic works.
    @MainActor func dress(_ window: UIWindow) {
        let style = mode.style, tint = accent.uiColor
        if window.overrideUserInterfaceStyle != style { window.overrideUserInterfaceStyle = style }
        if window.tintColor != tint { window.tintColor = tint }
    }
}

/// Keeps the app's windows in the chosen appearance, crossfading when it changes. Put once behind the root.
struct AppearanceApplier: View {
    private let store = AppearanceStore.shared
    var body: some View { Dresser(mode: store.mode, accent: store.accent, background: store.background).frame(width: 0, height: 0).accessibilityHidden(true) }

    private struct Dresser: UIViewRepresentable {
        let mode: AppearanceMode
        let accent: AccentChoice
        let background: AppBackground
        func makeUIView(context: Context) -> DressingView { DressingView() }
        func updateUIView(_ view: DressingView, context: Context) { view.apply(mode, accent, background) }
    }
    private final class DressingView: UIView {
        private var applied: (AppearanceMode, AccentChoice, AppBackground)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let window else { return }
            // Light or dark before the first picture; the tint, which every view hears of, after the update under way.
            let style = AppearanceStore.shared.mode.style
            if window.overrideUserInterfaceStyle != style { window.overrideUserInterfaceStyle = style }
            Task { [weak window] in if let window { AppearanceStore.shared.dress(window) } }
        }
        func apply(_ mode: AppearanceMode, _ accent: AccentChoice, _ background: AppBackground) {
            if let applied, applied == (mode, accent, background) { return }
            let first = applied == nil
            applied = (mode, accent, background)
            guard let scene = window?.windowScene else { return }
            for window in scene.windows {
                if first { AppearanceStore.shared.dress(window); continue }
                UIView.transition(with: window, duration: Design.Motion.Curve.move.duration, options: [.transitionCrossDissolve, .allowUserInteraction]) {
                    AppearanceStore.shared.dress(window)
                }
            }
        }
    }
}
