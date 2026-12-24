import SwiftUI
import FileManagerCore

/// The tile of a settings page: its badge and name, the state as a chip, and a small picture that shows the state itself.
struct SettingsTile: View {
    @EnvironmentObject private var model: AppModel
    let page: SettingsPage
    var body: some View {
        let fact = fact
        VStack(alignment: .leading, spacing: Design.Space.m) {
            HStack(alignment: .top, spacing: Design.Space.s) {
                SymbolTile(symbol: page.symbol, tint: page.tint, scale: 1.3)
                Spacer(minLength: 0)
                SettingsPicture(page: page).frame(width: 118, height: 58)
            }
            // The fact goes below the name where both do not fit: large text, narrow tiles.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: Design.Space.s) {
                    Text(page.title).font(.headline).foregroundStyle(Color.primary).lineLimit(1)
                    Spacer(minLength: 0)
                    if let fact { FactChip(fact, tint: page.tint) }
                }
                VStack(alignment: .leading, spacing: Design.Space.xs) {
                    Text(page.title).font(.headline).foregroundStyle(Color.primary).lineLimit(2)
                    if let fact { FactChip(fact, tint: page.tint) }
                }
            }
            .frame(minHeight: 28)
        }
        .padding(Design.Space.l)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .cardSurface(tint: page.tint)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(page.title).accessibilityValue(fact ?? "")
        .accessibilityAddTraits(.isButton)
    }
    private var fact: String? {
        switch page {
        case .appearance: return AppearanceStore.shared.mode.title
        case .files: return "\(Int(model.tileSize)) pt"
        case .playback: return model.muteAllMedia ? "Muted" : nil
        case .downloads: return model.downloads.badged(privately: model.inVault) ? "Busy" : nil
        case .storage: return StorageLook.shared.summary(of: model).map { Format.bytes($0.bytes) }
        case .security: return model.privacyTimeout.title
        case .duplicates, .backup, .device: return nil
        }
    }
}

/// The state of a page, drawn. Each moves only when what it stands for is going on.
private struct SettingsPicture: View {
    @EnvironmentObject private var model: AppModel
    let page: SettingsPage
    var body: some View {
        Group {
            switch page {
            case .appearance: Windows()
            case .files: Tiles(size: model.tileSize, tint: page.tint)
            case .playback: SoundBars(muted: model.muteAllMedia, tint: page.tint)
            case .downloads: Arriving(busy: model.downloads.badged(privately: model.inVault), tint: page.tint)
            case .storage: Shares(summary: StorageLook.shared.summary(of: model))
            case .duplicates: Twins(tint: page.tint)
            case .security: Ripples(active: true, tint: page.tint, rings: 2).overlay { Image(systemName: "lock.fill").font(.title2.weight(.semibold)).foregroundStyle(page.tint) }
            case .backup: Copies(tint: page.tint)
            case .device: EmptyView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
        .accessibilityHidden(true)
    }

    /// Two small windows, light and dark, the chosen one in front, with the accent on them.
    private struct Windows: View {
        private let store = AppearanceStore.shared
        @Environment(\.colorScheme) private var scheme
        var body: some View {
            let dark = scheme == .dark
            ZStack {
                window(dark: !dark).offset(x: -22, y: -6).scaleEffect(0.86).opacity(store.mode == .system ? 1 : 0.55)
                window(dark: dark).offset(x: 14, y: 3)
            }
            .motion(Design.Motion.lift, value: store.mode).motion(value: store.accent)
        }
        private func window(dark: Bool) -> some View {
            RoundedRectangle.rounded(8).fill(Color(white: dark ? 0.1 : 0.97))
                .overlay(alignment: .topLeading) {
                    VStack(alignment: .leading, spacing: 4) {
                        Capsule().fill(store.accent.color).frame(width: 26, height: 7)
                        ForEach(0..<2, id: \.self) { _ in RoundedRectangle.rounded(3).fill(Color(white: dark ? 0.24 : 0.86)).frame(height: 9) }
                    }
                    .padding(7)
                }
                .overlay { RoundedRectangle.rounded(8).strokeBorder(Color(white: 0.5, opacity: 0.45), lineWidth: 0.75) }
                .frame(width: 70, height: 48)
        }
    }
    /// As many tiles as the chosen size leaves room for.
    private struct Tiles: View {
        let size: Double
        let tint: Color
        var body: some View {
            let rows = size < 150 ? 3 : size < 230 ? 2 : 1, side = (54 - CGFloat(rows - 1) * 4) / CGFloat(rows)
            LazyHGrid(rows: Array(repeating: GridItem(.fixed(side), spacing: 4), count: rows), spacing: 4) {
                ForEach(0..<(rows * (rows == 1 ? 2 : rows == 2 ? 4 : 6)), id: \.self) { index in
                    RoundedRectangle.rounded(side * 0.24).fill(tint.opacity(index % 3 == 0 ? 0.8 : index % 3 == 1 ? 0.5 : 0.3)).frame(width: side, height: side)
                }
            }
            .motion(value: rows)
        }
    }
    /// A sound that plays, or a flat line while everything is muted.
    private struct SoundBars: View {
        let muted: Bool
        let tint: Color
        var body: some View {
            Ambient(active: !muted, fps: 20) { time in
                HStack(spacing: 4) {
                    ForEach(0..<13, id: \.self) { index in
                        let beat = abs(sin(time * 2.1 + Double(index) * 0.9) * cos(time * 0.9 + Double(index) * 0.35))
                        Capsule().fill(tint.opacity(0.45 + 0.55 * beat)).frame(width: 5, height: muted ? 5 : 8 + 40 * beat)
                    }
                }
            }
            .motion(value: muted)
        }
    }
    /// Pieces fall into the tray while something downloads.
    private struct Arriving: View {
        let busy: Bool
        let tint: Color
        var body: some View {
            Ambient(active: busy) { time in
                ZStack(alignment: .bottom) {
                    ForEach(0..<3, id: \.self) { index in
                        let part = busy ? (time * 0.5 + Double(index) / 3).truncatingRemainder(dividingBy: 1) : 0.62 - Double(index) * 0.18
                        RoundedRectangle.rounded(4).fill(tint.opacity(sin(part * .pi) * 0.9 + 0.1)).frame(width: 14, height: 14)
                            .offset(x: CGFloat(index - 1) * 20, y: -46 + 36 * part)
                    }
                    UnevenRoundedRectangle(cornerRadii: .init(bottomLeading: 9, bottomTrailing: 9), style: .continuous).stroke(tint, lineWidth: 3).frame(width: 74, height: 22)
                        .mask(alignment: .bottom) { Rectangle().frame(height: 21).offset(y: 2) }
                }
                .padding(.trailing, 6)
            }
        }
    }
    private struct Shares: View {
        let summary: StorageSummary?
        var body: some View {
            HStack(alignment: .bottom, spacing: 7) {
                let shares = summary?.shares ?? [], top = Double(max(1, shares.map(\.bytes).max() ?? 1))
                ForEach(shares) { share in
                    Capsule().fill(Design.color(share.group.kind).gradient).frame(width: 13, height: max(13, 54 * Double(share.bytes) / top))
                }
            }
            .frame(maxHeight: .infinity, alignment: .bottom)
            .motion(Design.Motion.fill, value: summary)
        }
    }
    /// Two of the same thing, one about to go.
    private struct Twins: View {
        let tint: Color
        var body: some View {
            ZStack {
                sheet.opacity(0.4).rotationEffect(.degrees(9)).offset(x: 20, y: 2)
                sheet.rotationEffect(.degrees(-5)).offset(x: -8)
            }
            .padding(.trailing, 18)
        }
        private var sheet: some View {
            RoundedRectangle.rounded(7).fill(tint.gradient).frame(width: 40, height: 50)
                .overlay { VStack(spacing: 5) { ForEach(0..<3, id: \.self) { _ in Capsule().fill(.white.opacity(0.75)).frame(width: 22, height: 3) } } }
        }
    }
    /// From here to a safe place.
    private struct Copies: View {
        let tint: Color
        var body: some View {
            HStack(spacing: 6) {
                Image(systemName: "ipad.landscape").font(.title2)
                FlowDots(tint: tint, count: 4)
                Image(systemName: "externaldrive.fill.badge.checkmark").font(.title2)
            }
            .foregroundStyle(tint)
        }
    }
}
