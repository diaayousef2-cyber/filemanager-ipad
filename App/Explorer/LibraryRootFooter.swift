import SwiftUI
import FileManagerCore

private enum LibraryPlace: String, CaseIterable, Identifiable {
    case trash, settings
    var id: String { rawValue }
    var title: String { self == .trash ? "Recently Deleted" : "Settings" }
    var symbol: String { self == .trash ? "trash.fill" : "gearshape.fill" }
}

/// Recently Deleted and Settings below the root listing as folder-sized tiles or list cards.
/// Dropping items on Recently Deleted moves them there.
struct LibraryRootFooter: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        Group { if model.display.layout == .grid { tiles } else { cards } }
            .padding(.top, Design.Space.s).padding(.bottom, Design.Space.xl)
    }

    /// Same sizes as the icon grid (`TileFit`, `TileMetrics`).
    private var tiles: some View {
        PlaceTiles(tileSize: model.display.tileSize) {
            ForEach(LibraryPlace.allCases) { place in
                PlaceButton(place: place, detail: detail(place)) { open(place) } label: { targeted in
                    VStack(spacing: Design.Space.xxs) {
                        PlaceGlyph(symbol: place.symbol, targeted: targeted).aspectRatio(1 / 0.8, contentMode: .fit).padding(.bottom, Design.Space.xs)
                        Text(place.title).font(.subheadline.weight(.medium)).lineLimit(2).multilineTextAlignment(.center).foregroundStyle(.primary)
                        Text(detail(place)).font(.caption).foregroundStyle(.secondary).lineLimit(1).contentTransition(.numericText())
                    }
                    .padding(TileMetrics.padding)
                    .frame(maxWidth: .infinity, alignment: .top)
                }
            }
        }
    }

    private var cards: some View {
        HStack(spacing: Design.Space.m) {
            ForEach(LibraryPlace.allCases) { place in
                PlaceButton(place: place, detail: detail(place)) { open(place) } label: { targeted in
                    HStack(spacing: Design.Space.m) {
                        PlaceGlyph(symbol: place.symbol, targeted: targeted).frame(width: 44, height: 38)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(place.title).foregroundStyle(.primary).lineLimit(1)
                            Text(detail(place)).font(.caption).foregroundStyle(.secondary).lineLimit(1).contentTransition(.numericText())
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.forward").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, Design.Space.l).padding(.vertical, Design.Space.s)
                    .frame(maxWidth: .infinity, minHeight: 60)
                    .background(targeted ? Design.accent.opacity(0.2) : Design.panel, in: .rounded(Design.Radius.panel))
                }
            }
        }
        .padding(.horizontal, Design.Space.l + 4)
    }

    private func detail(_ place: LibraryPlace) -> String {
        switch place {
        case .trash:
            guard let count = model.trashCount else { return " " }
            return count == 0 ? "Empty" : Format.count(count, "item")
        case .settings:
            return model.inVault ? "Security and options" : "Options and privacy"
        }
    }
    private func open(_ place: LibraryPlace) {
        switch place {
        case .trash: model.show(.trash)
        case .settings: model.openSettings()
        }
    }
}

/// A place that is not a folder: its symbol on a quiet plate as large as the folders beside it.
private struct PlaceGlyph: View {
    let symbol: String
    let targeted: Bool
    var body: some View {
        GeometryReader { bounds in
            let height = bounds.size.height
            RoundedRectangle(cornerRadius: min(Design.Radius.tile, height * 0.22), style: .continuous)
                .fill((targeted ? Design.accent : Color.slate).opacity(targeted ? 0.35 : 0.16).gradient)
                .overlay {
                    Image(systemName: symbol).font(.system(size: height * 0.42, weight: .medium)).symbolRenderingMode(.hierarchical)
                        .foregroundStyle(targeted ? Design.accent : Color.slate)
                }
        }
        .accessibilityHidden(true)
    }
}

/// A place's button: hover lift, menu and, for Recently Deleted, a drop target for dragged items.
private struct PlaceButton<Label: View>: View {
    @EnvironmentObject private var model: AppModel
    let place: LibraryPlace
    let detail: String
    let action: () -> Void
    @ViewBuilder let label: (_ targeted: Bool) -> Label
    @State private var targeted = false
    var body: some View {
        Button(action: action) { label(targeted).contentShape(.rounded()) }
            .buttonStyle(.pressCard).hovers(.lift, radius: Design.Radius.tile + 6)
            .contextMenu {
                Button("Open", systemImage: place == .trash ? "trash" : "gearshape", action: action)
                if place == .trash {
                    Button("Empty Recently Deleted", systemImage: "trash.slash", role: .destructive) { model.confirmation = .emptyTrash }
                        .disabled(model.trashCount == 0)
                }
            }
            .takesRows(place == .trash ? .trash : nil, targeted: $targeted)
            .scaleEffect(targeted ? 1.04 : 1).motion(Design.Motion.quick, value: targeted)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(place.title)
            .accessibilityValue(detail)
            .accessibilityAddTraits(.isButton)
            .accessibilityHint(place == .trash ? "Opens Recently Deleted. Drop items here to delete them." : "Opens Settings.")
            .accessibilityIdentifier("place." + place.rawValue)
    }
}

/// The places in a row, as wide as the grid's tiles (two always fit). Laid out in one pass from
/// the width offered: a width measured and fed back would make the self-sizing cell around it
/// lay itself out again and again while the app is resized.
private struct PlaceTiles: Layout {
    let tileSize: Double
    private func side(_ width: CGFloat) -> CGFloat { CGFloat(TileFit(width: width, wanted: tileSize, spacing: TileMetrics.spacing, inset: TileMetrics.inset).side) }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? (TileMetrics.inset * 2 + (tileSize + TileMetrics.spacing) * CGFloat(subviews.count))
        let tile = side(width)
        let height = subviews.map { $0.sizeThatFits(ProposedViewSize(width: tile, height: nil)).height }.max() ?? 0
        return CGSize(width: width, height: height)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let tile = side(bounds.width)
        var x = bounds.minX + TileMetrics.inset
        for subview in subviews {
            subview.place(at: CGPoint(x: x, y: bounds.minY), proposal: ProposedViewSize(width: tile, height: nil))
            x += tile + TileMetrics.spacing
        }
    }
}
