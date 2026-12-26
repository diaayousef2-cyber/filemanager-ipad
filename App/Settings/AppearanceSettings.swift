import SwiftUI

/// Light or dark, the background and the accent. All change at once, everywhere.
struct AppearanceSettings: View {
    private let store = AppearanceStore.shared
    @Environment(\.dynamicTypeSize) private var type
    var body: some View {
        SettingsForm("Appearance") {
            Section {
                FilledGrid(minimum: type.isAccessibilitySize ? 120 : 92) {
                    ForEach(AppearanceMode.allCases) { mode in
                        ModeTile(mode: mode, selected: store.mode == mode) { Haptics.select(); store.mode = mode }
                    }
                }
                .frame(maxWidth: .infinity).padding(.vertical, Design.Space.s)
                .setting("appearance.mode")
            } footer: { Text("Automatic follows the iPad.") }
            Section {
                TileGrid(minimum: 104, spacing: Design.Space.m) {
                    ForEach(AppBackground.allCases) { choice in
                        BackgroundTile(choice: choice, selected: store.background == choice) { Haptics.select(); store.background = choice }
                    }
                }
                .padding(.vertical, Design.Space.s)
                .setting("appearance.background")
            } header: { Text("Background") } footer: { Text("Pure Black is black where the app is dark and plain white where it is light.") }
            Section("Accent") {
                TileGrid(minimum: 72, spacing: Design.Space.m) {
                    ForEach(AccentChoice.allCases) { choice in
                        AccentSwatch(choice: choice, selected: store.accent == choice) { Haptics.select(); store.accent = choice }
                    }
                }
                .padding(.vertical, Design.Space.s)
                .setting("appearance.accent")
            }
        }
    }
}

/// A tiny window in each appearance.
private struct ModeTile: View {
    let mode: AppearanceMode
    let selected: Bool
    let choose: () -> Void
    var body: some View {
        Button(action: choose) {
            VStack(spacing: Design.Space.s) {
                picture
                    .frame(maxWidth: 150).aspectRatio(1.35, contentMode: .fit)
                    .clipShape(.rounded(Design.Radius.control))
                    .overlay { RoundedRectangle.rounded(Design.Radius.control).stroke(selected ? Design.accent : Design.hairline, lineWidth: selected ? 3 : 1) }
                Label(mode.title, systemImage: selected ? "checkmark.circle.fill" : "circle")
                    .font(.subheadline.weight(selected ? .semibold : .regular)).foregroundStyle(selected ? Design.accent : Color.primary)
                    .contentTransition(.symbolEffect(.replace))
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressCard)
        .hovers(.highlight, radius: Design.Radius.tile)
        .motion(Design.Motion.quick, value: selected)
        .accessibilityElement(children: .ignore).accessibilityLabel(mode.title)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("appearance." + mode.rawValue)
    }
    @ViewBuilder private var picture: some View {
        switch mode {
        case .light: MiniWindow().environment(\.colorScheme, .light)
        case .dark: MiniWindow().environment(\.colorScheme, .dark)
        case .system:
            ZStack {
                MiniWindow().environment(\.colorScheme, .light)
                MiniWindow().environment(\.colorScheme, .dark).mask { DiagonalHalf() }
            }
        }
    }
}
/// The same small window on each background, in the appearance the app has now.
private struct BackgroundTile: View {
    let choice: AppBackground
    let selected: Bool
    let choose: () -> Void
    var body: some View {
        Button(action: choose) {
            VStack(spacing: Design.Space.s) {
                MiniWindow(background: choice)
                    .aspectRatio(1.35, contentMode: .fit).clipShape(.rounded(Design.Radius.control))
                    .overlay { RoundedRectangle.rounded(Design.Radius.control).stroke(selected ? Design.accent : Design.hairline, lineWidth: selected ? 3 : 1) }
                HStack(spacing: Design.Space.xs) {
                    if selected { Image(systemName: "checkmark.circle.fill").foregroundStyle(Design.accent).arrives(scale: 0.4) }
                    Text(choice.title).foregroundStyle(selected ? Design.accent : Color.primary).lineLimit(1).minimumScaleFactor(0.75)
                }
                .font(.footnote.weight(selected ? .semibold : .regular))
            }
            .frame(maxWidth: .infinity).contentShape(Rectangle())
        }
        .buttonStyle(.pressCard)
        .hovers(.highlight, radius: Design.Radius.tile)
        .motion(Design.Motion.quick, value: selected)
        .accessibilityElement(children: .ignore).accessibilityLabel(choice.title)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("background." + choice.rawValue)
    }
}
private struct DiagonalHalf: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.maxX, y: rect.minY)); path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY)); path.closeSubpath()
        }
    }
}
private struct MiniWindow: View {
    /// Nil: the one in use.
    var background: AppBackground?
    var body: some View {
        let look = background ?? AppearanceStore.shared.background, light = look.light ?? Design.Topic.calm.color
        GeometryReader { space in
            let unit = space.size.width / 12
            VStack(alignment: .leading, spacing: unit * 0.8) {
                HStack(spacing: unit * 0.5) {
                    Circle().fill(Design.accent).frame(width: unit * 1.4, height: unit * 1.4)
                    Capsule().fill(Color.primary.opacity(0.7)).frame(width: unit * 4, height: unit * 0.7)
                }
                HStack(spacing: unit * 0.6) {
                    ForEach(Array([Design.accent, Design.Topic.pictures.color, Design.Topic.videos.color].enumerated()), id: \.offset) { _, color in
                        VStack(spacing: unit * 0.4) {
                            RoundedRectangle.rounded(unit * 0.7).fill(color.opacity(0.35)).aspectRatio(1.1, contentMode: .fit)
                            Capsule().fill(Color.primary.opacity(0.25)).frame(height: unit * 0.4)
                        }
                    }
                }
                .padding(unit * 0.7).background(Color(uiColor: look.shades.panel), in: .rounded(unit))
                .overlay { RoundedRectangle.rounded(unit).strokeBorder(Color.primary.opacity(look.edge), lineWidth: 0.75) }
            }
            .padding(unit).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background {
                Color(uiColor: look.shades.canvas)
                if look.lit { LinearGradient(colors: [light.opacity(0.22), light.opacity(0)], startPoint: .top, endPoint: .bottom) }
            }
        }
        .accessibilityHidden(true)
    }
}

private struct AccentSwatch: View {
    let choice: AccentChoice
    let selected: Bool
    let choose: () -> Void
    var body: some View {
        Button(action: choose) {
            VStack(spacing: 6) {
                Circle().fill(choice.color.gradient).frame(width: 40, height: 40)
                    .overlay { if selected { Image(systemName: "checkmark").font(.headline).foregroundStyle(Design.onAccent).arrives(scale: 0.4) } }
                    .padding(4)
                    .overlay { Circle().stroke(choice.color, lineWidth: 2.5).opacity(selected ? 1 : 0).scaleEffect(selected ? 1 : 0.86) }
                Text(choice.title).font(.caption).foregroundStyle(selected ? Color.primary : Color.secondary).lineLimit(1).minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, minHeight: 72).contentShape(Rectangle())
        }
        .buttonStyle(.press)
        .hovers(.highlight)
        .motion(Design.Motion.pop, value: selected)
        .accessibilityElement(children: .ignore).accessibilityLabel(choice.title)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("accent." + choice.rawValue)
    }
}
