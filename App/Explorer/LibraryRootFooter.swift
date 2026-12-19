import SwiftUI

private enum LibraryPlace: String, CaseIterable, Identifiable {
    case trash, settings
    var id: String { rawValue }
    var title: String { self == .trash ? "Recently Deleted" : "Settings" }
    var symbol: String { self == .trash ? "trash" : "gearshape" }
}

/// Recently Deleted and Settings below the root listing as folder-sized tiles or list cards.
/// Dropping items on Recently Deleted moves them there.
struct LibraryRootFooter: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        Group {
            if model.layout == .grid { tiles } else { cards }
        }
        .padding(.vertical, Design.Space.l)
    }

    /// Same metrics as the icon grid (`ExplorerCoordinator.section`): two tiles always fit.
    private var tiles: some View {
        let spacing = Design.Space.m, inset = Design.Space.l
        let imageHeight = (model.tileSize * 0.78).rounded()
        return PlaceTiles(tileSize: CGFloat(model.tileSize), spacing: spacing, inset: inset) {
            ForEach(LibraryPlace.allCases) { place in
                PlaceButton(place: place, detail: detail(place)) { open(place) } label: { targeted in
                    VStack(alignment: .leading, spacing: Design.Space.xs) {
                        Rectangle().fill(Color.slate.opacity(targeted ? 0.24 : 0.08).gradient)
                            .overlay {
                                Image(systemName: place.symbol).font(.system(size: 40, weight: .light))
                                    .symbolRenderingMode(.hierarchical).foregroundStyle(Color.slate.gradient)
                            }
                            .frame(height: imageHeight)
                            .clipShape(RoundedRectangle(cornerRadius: Design.Radius.tile, style: .continuous))
                            .padding(.bottom, Design.Space.xs)
                        Text(place.title).font(.subheadline.weight(.medium)).lineLimit(2).foregroundStyle(.primary)
                        Text(detail(place)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
            }
        }
    }

    private var cards: some View {
        HStack(spacing: Design.Space.m) {
            ForEach(LibraryPlace.allCases) { place in
                PlaceButton(place: place, detail: detail(place)) { open(place) } label: { targeted in
                    HStack(spacing: Design.Space.m) {
                        Image(systemName: place.symbol).font(.title3).symbolRenderingMode(.hierarchical).foregroundStyle(Color.slate)
                            .frame(width: 44, height: 44)
                            .background(Color.slate.opacity(targeted ? 0.24 : 0.1), in: RoundedRectangle(cornerRadius: Design.Radius.control, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(place.title).foregroundStyle(.primary).lineLimit(1)
                            Text(detail(place)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.forward").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, Design.Space.l).padding(.vertical, Design.Space.s)
                    .frame(maxWidth: .infinity, minHeight: 60)
                    .background(Design.panel, in: RoundedRectangle(cornerRadius: Design.Radius.control, style: .continuous))
                }
            }
        }
        .padding(.horizontal, Design.Space.l + 4)
    }

    private func detail(_ place: LibraryPlace) -> String {
        switch place {
        case .trash:
            guard let count = model.trashCount else { return " " }
            return count == 0 ? "Empty" : AppModel.count(count, "item")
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

/// A place's button: hover lift, menu and, for Recently Deleted, a drop target for dragged items.
private struct PlaceButton<Label: View>: View {
    @EnvironmentObject private var model: AppModel
    let place: LibraryPlace
    let detail: String
    let action: () -> Void
    @ViewBuilder let label: (_ targeted: Bool) -> Label
    @State private var targeted = false
    var body: some View {
        Button(action: action) { label(targeted).contentShape(RoundedRectangle(cornerRadius: Design.Radius.tile, style: .continuous)) }
            .buttonStyle(.plain)
            .hoverEffect(.lift)
            .contextMenu {
                Button("Open", systemImage: place == .trash ? "trash" : "gearshape", action: action)
                if place == .trash {
                    Button("Empty Recently Deleted", systemImage: "trash.slash", role: .destructive) { model.confirmation = .emptyTrash }
                        .disabled(model.trashCount == 0)
                }
            }
            .dropDestination(for: DraggedItem.self) { items, _ in
                place == .trash && model.trashDragged(items.map(\.id))
            } isTargeted: { targeted = $0 && place == .trash }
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
    let tileSize: CGFloat
    let spacing: CGFloat
    let inset: CGFloat

    /// Same metrics as the icon grid (`ExplorerCoordinator.section`).
    private func tileWidth(_ width: CGFloat) -> CGFloat {
        let available = max(1, width - inset * 2)
        let columns = max(1, Int((available + spacing) / (tileSize + spacing)))
        let fitted = (available - spacing * CGFloat(columns - 1)) / CGFloat(columns)
        return max(1, min(fitted, (available - spacing) / 2))
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? (inset * 2 + (tileSize + spacing) * CGFloat(subviews.count))
        let tile = tileWidth(width)
        let height = subviews.map { $0.sizeThatFits(ProposedViewSize(width: tile, height: nil)).height }.max() ?? 0
        return CGSize(width: width, height: height)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let tile = tileWidth(bounds.width)
        var x = bounds.minX + inset
        for subview in subviews {
            subview.place(at: CGPoint(x: x, y: bounds.minY), proposal: ProposedViewSize(width: tile, height: nil))
            x += tile + spacing
        }
    }
}
