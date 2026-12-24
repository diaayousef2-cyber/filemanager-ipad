import SwiftUI
import FileManagerCore

/// What one cell shows. Plain values: a cell redraws only when its own state changes.
struct ExplorerCellState: Equatable {
    var entry: ExplorerEntry
    var style: TileStyle
    var selected: Bool
    var highlighted: Bool
    var cut: Bool
    var artwork: ExplorerEntry? = nil
    var subtitleOverride: String? = nil
    var tint: Color? = nil
    /// Dragged rows would drop into it.
    var targeted = false
    /// Dragged rows are over it and it does not take them.
    var refused = false
    /// It is being dragged: its place shows, not it.
    var lifted = false
    /// Height of the picture in the icons view; nil for a square one.
    var pictureHeight: CGFloat? = nil
    /// The list is wide enough for columns.
    var columns = false
    var subtitle: String { subtitleOverride ?? entry.secondaryLine }
}

// MARK: Pictures

/// The picture of an item: its thumbnail, another file's chosen for it, or a drawing of what it is. Folders and
/// albums show what is in them.
struct ExplorerArtworkImage: View {
    let entry: ExplorerEntry
    let artwork: ExplorerEntry?
    let style: TileStyle
    let model: AppModel
    var symbolSize: CGFloat = 38
    var tint: Color? = nil
    var targeted = false
    var body: some View {
        if entry.folder {
            PeekReader(entry, model: model, active: !style.obscured) { peek in
                FolderArtwork(entry: entry, artwork: artwork, peek: peek, style: style, model: model, symbolSize: symbolSize, tint: tint, targeted: targeted)
            }
        } else if let artwork { picture(artwork) }
        else if !ThumbnailLoader.supports(entry) { DocumentGlyph(kind: entry.kind, ext: entry.ext) }
        else {
            picture(entry)
                .overlay(alignment: .bottomTrailing) { if entry.kind == .video, symbolSize > 24, !style.gallery { PictureBadge(symbol: "play.fill", large: true) } }
        }
    }
    private func picture(_ shown: ExplorerEntry) -> some View {
        TileImage(entry: shown, style: style, model: model, symbolSize: symbolSize).clipShape(.rounded(symbolSize > 24 ? Design.Radius.control + 2 : Design.Radius.control - 2))
    }
}
/// A folder or an album with what is known of its contents.
struct FolderArtwork: View {
    let entry: ExplorerEntry
    let artwork: ExplorerEntry?
    let peek: FolderPeek?
    let style: TileStyle
    let model: AppModel
    var symbolSize: CGFloat = 38
    var tint: Color?
    var targeted = false
    var body: some View {
        if entry.albumID != nil {
            AlbumStack(tint: tint ?? Design.accent, smart: entry.childCount == nil, peek: peek, cover: artwork, open: targeted, style: style, model: model)
        } else {
            let look = FolderLook(entry, peek: peek, own: tint), filled = (entry.childCount ?? 0) > 0
            if artwork != nil || entry.annotation?.folderArtwork != nil {
                FolderPicture(look: look, peek: peek, filled: true, open: targeted, style: style, model: model) {
                    TileImage(entry: artwork ?? entry, style: style, model: model, symbolSize: symbolSize)
                }
            } else {
                FolderPicture(look: look, peek: peek, filled: filled, open: targeted, style: style, model: model)
            }
        }
    }
}
/// What a picture stands for, in its corner.
private struct PictureBadge: View {
    let symbol: String
    let large: Bool
    var body: some View {
        Image(systemName: symbol).font(large ? .footnote.weight(.semibold) : .system(size: 9, weight: .bold)).foregroundStyle(.white)
            .padding(large ? 8 : 4).background(.black.opacity(0.45), in: Circle()).padding(large ? 6 : 2)
            .accessibilityHidden(true)
    }
}

// MARK: Icons

/// An icon-view cell. Two looks:
/// - Gallery (photos, GIFs and videos in their own sections): the picture fills the whole cell, cells almost touch,
///   and the name is small text on the picture (or hidden entirely).
/// - Standard (folders and documents): a card with the picture, the name and a fact.
struct ExplorerGridCell: View {
    let state: ExplorerCellState
    let model: AppModel
    var body: some View {
        let style = state.style, shape = RoundedRectangle(cornerRadius: style.gallery ? Design.Radius.small : Design.Radius.card, style: .continuous)
        let tint = state.tint ?? Design.accent, marked = state.highlighted || state.targeted || state.selected
        Group {
            if style.gallery { GalleryTile(state: state, model: model) }
            else if state.entry.folder { FolderTile(state: state, model: model) }
            else { DocumentTile(state: state, model: model) }
        }
        .opacity(state.lifted ? 0 : 1)
        .overlay {
            if state.lifted { LiftedPlace(radius: style.gallery ? Design.Radius.small : Design.Radius.card).transition(.opacity) }
            if style.gallery, state.selected, !state.lifted { shape.fill(tint.opacity(0.22)) }
            shape.strokeBorder(state.refused ? Design.danger : tint, lineWidth: state.refused || (marked && !state.lifted) ? (style.gallery ? 3 : 4) : 0)
        }
        .overlay(alignment: style.gallery ? .bottomTrailing : .topTrailing) {
            if style.selecting || state.selected { SelectionMark(selected: state.selected).scaleEffect(style.gallery ? 1 : 1.2).padding(style.gallery ? 6 : 12).arrives(scale: 0.5) }
        }
        .opacity(state.cut ? 0.45 : 1)
        .scaleEffect(state.targeted ? 1.05 : state.selected ? (style.gallery ? 0.95 : 1.025) : 1)
        .elevation(state.selected && !style.gallery ? .floating : .flat)
        .contentShape(shape).contentShape(.hoverEffect, shape).hoverEffect(.lift)
        .motion(Design.Motion.lift, value: [state.selected, state.highlighted, state.targeted, style.selecting, state.cut, state.refused, state.lifted])
        // Identity per item: a reused cell never shows the previous item's picture, or a change from its state.
        .id(state.entry.id)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(state.entry.displayedName)
        .accessibilityValue(state.subtitleOverride ?? state.entry.accessibilityDetail)
        .accessibilityAddTraits(state.selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityHint(style.selecting ? "Selects it." : state.entry.albumID != nil ? "Opens the album." : state.entry.folder ? "Opens the folder." : "Opens the file.")
    }
}

/// A folder or album as a card washed in the color of what it holds, with its pictures looking out.
private struct FolderTile: View {
    let state: ExplorerCellState
    let model: AppModel
    var body: some View {
        let entry = state.entry
        PeekReader(entry, model: model, active: !state.style.obscured) { peek in
            let tint = entry.albumID != nil ? state.tint ?? Design.accent : FolderLook(entry, peek: peek, own: state.tint).tint
            TileCard(state: state, tint: tint) {
                FolderArtwork(entry: entry, artwork: state.artwork, peek: peek, style: state.style, model: model, tint: state.tint, targeted: state.targeted)
                    .padding(.horizontal, 6).padding(.top, 6)
            }
        }
    }
}
private struct DocumentTile: View {
    let state: ExplorerCellState
    let model: AppModel
    var body: some View {
        TileCard(state: state, tint: nil) {
            ExplorerArtworkImage(entry: state.entry, artwork: state.artwork, style: state.style, model: model, tint: state.tint, targeted: state.targeted)
        }
    }
}
/// The card of a tile: picture above, name and one fact below.
private struct TileCard<Picture: View>: View {
    let state: ExplorerCellState
    let tint: Color?
    @ViewBuilder let picture: Picture
    var body: some View {
        let entry = state.entry, style = state.style
        VStack(alignment: .leading, spacing: 0) {
            picture.frame(maxWidth: .infinity).frame(height: state.pictureHeight ?? style.imageHeight)
            if !style.hidesStandardNames {
                VStack(alignment: .leading, spacing: Design.Space.xxs) {
                    Text(style.displayName(entry)).font(.subheadline.weight(.semibold)).lineLimit(2).foregroundStyle(Color.primary)
                    Spacer(minLength: 0)
                    HStack(spacing: 5) {
                        if let tint { Circle().fill(tint).frame(width: 6, height: 6) }
                        Text(state.subtitle).monospacedDigit().lineLimit(1).contentTransition(.numericText())
                    }
                    .font(.caption).foregroundStyle(Color.secondary)
                    if style.showsLocations {
                        Text(entry.location.map { $0.isEmpty ? style.rootName : $0 } ?? " ").font(.caption2).foregroundStyle(Color.secondary).lineLimit(1).truncationMode(.middle)
                    }
                }
                .multilineTextAlignment(.leading)
                .padding(.horizontal, Design.Space.xs).padding(.top, Design.Space.s)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .padding(TileMetrics.padding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .overlay { if state.selected || state.targeted { RoundedRectangle.rounded(Design.Radius.card).fill((state.tint ?? Design.accent).opacity(0.2)).allowsHitTesting(false) } }
        .cardSurface(tint: state.selected || state.targeted ? state.tint ?? Design.accent : tint)
    }
}

private struct GalleryTile: View {
    let state: ExplorerCellState
    let model: AppModel
    var body: some View {
        let entry = state.entry, style = state.style
        TileImage(entry: state.artwork ?? entry, style: style, model: model)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .bottom) {
                if !style.hideNames {
                    // One line on a soft shade for contrast. Right-to-left names sit in the lower right.
                    let name = style.displayName(entry), rightToLeft = Self.readsRightToLeft(name)
                    Text(name).font(.caption2.weight(.semibold)).foregroundStyle(.white).lineLimit(1).truncationMode(.tail)
                        .environment(\.layoutDirection, rightToLeft ? .rightToLeft : .leftToRight)
                        .frame(maxWidth: .infinity, alignment: rightToLeft ? .trailing : .leading)
                        .padding(.horizontal, 6).padding(.bottom, 4).padding(.top, 18)
                        .background { LinearGradient(colors: [.clear, .black.opacity(0.5)], startPoint: .top, endPoint: .bottom) }
                }
            }
            .overlay(alignment: .topLeading) {
                if entry.kind == .video {
                    HStack(spacing: 4) { Image(systemName: "play.fill"); LengthLabel(entry: entry, style: style, model: model) }
                        .font(.caption2.weight(.bold)).foregroundStyle(.white)
                        .padding(.horizontal, 6).padding(.vertical, 3).background(.black.opacity(0.4), in: Capsule()).padding(5)
                }
            }
            .clipShape(.rounded(Design.Radius.small))
    }
    /// True when the first letter with a direction is Hebrew, Arabic, Syriac, Thaana or N'Ko.
    static func readsRightToLeft(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF: return true
            default: if CharacterSet.letters.contains(scalar) { return false }
            }
        }
        return false
    }
}

// MARK: List

/// A list-view row: small picture, name, details. A wide list shows date, size and kind in columns.
struct ExplorerListRow: View {
    let state: ExplorerCellState
    let model: AppModel
    var body: some View {
        let entry = state.entry
        HStack(spacing: 14) {
            if state.style.selecting { SelectionMark(selected: state.selected).arrives(x: -16, scale: 0.6) }
            ExplorerArtworkImage(entry: entry, artwork: state.artwork, style: state.style, model: model, symbolSize: 20, tint: state.tint, targeted: state.targeted)
                .frame(width: 48, height: 44)
            VStack(alignment: .leading, spacing: 3) {
                Text(state.style.displayName(entry)).fontWeight(entry.folder ? .semibold : .medium).foregroundStyle(.primary).lineLimit(1).truncationMode(.middle)
                if let line { Text(line).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer(minLength: Design.Space.s)
            if state.columns { columns }
            if entry.folder, !state.style.selecting { Image(systemName: "chevron.forward").font(.caption.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true) }
        }
        .frame(minHeight: Design.Size.touch)
        .opacity(state.lifted ? 0 : state.cut ? 0.45 : 1)
        .overlay { if state.lifted { LiftedPlace(radius: Design.Radius.control).transition(.opacity) } }
        .contentShape(Rectangle())
        .motion(Design.Motion.quick, value: [state.style.selecting, state.selected, state.targeted, state.lifted])
        .id(entry.id)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(entry.displayedName)
        .accessibilityValue(state.subtitleOverride ?? entry.accessibilityDetail)
        .accessibilityAddTraits(state.selected ? [.isButton, .isSelected] : .isButton)
    }
    private var columns: some View {
        let entry = state.entry
        return HStack(spacing: Design.Space.l) {
            Text(Self.date(entry.deleted ?? entry.modified)).frame(width: 150, alignment: .leading)
            Text(entry.secondaryLine).monospacedDigit().frame(width: 86, alignment: .trailing)
            Text(entry.albumID == nil ? entry.kind.title : "Album").frame(width: 104, alignment: .leading)
        }
        .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
    }
    private static func date(_ date: Date) -> String { date == .distantPast ? "" : date.formatted(date: .abbreviated, time: .shortened) }
    /// What the columns do not already say.
    private var line: String? {
        let entry = state.entry
        if let override = state.subtitleOverride { return override }
        var parts = state.columns ? [] : [entry.secondaryLine]
        if let seconds = entry.duration { parts.append(PlayerTime.text(seconds)) }
        if !state.columns, !entry.inTrash { parts.append(Self.date(entry.modified)) }
        if state.style.showsLocations, let location = entry.location { parts.append(location.isEmpty ? state.style.rootName : location) }
        parts.removeAll(where: \.isEmpty)
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

// MARK: Section headers

/// Whether a header is held at the top while its rows pass under it.
@MainActor @Observable final class PinState { var pinned = false }

/// A section header: kind, count, and folding. Held at the top it floats on glass.
struct ExplorerSectionHeader: View {
    let title: String
    let symbol: String?
    var tint = Design.accent
    let count: Int
    let collapsed: Bool
    let list: Bool
    /// Grows with the tiles under it.
    var scale: CGFloat = 1
    @ScaledMetric(relativeTo: .headline) private var line: CGFloat = 18
    let pin: PinState
    var select: (() -> Void)? = nil
    let toggle: () -> Void
    var body: some View {
        Button(action: toggle) { label }
            .buttonStyle(.pressCard)
            .padding(.horizontal, list ? 0 : Design.Space.l - Design.Space.xs)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contextMenu {
                if let select { Button("Select " + title, systemImage: "checkmark.circle", action: select) }
                Button(collapsed ? "Unfold" : "Fold", systemImage: collapsed ? "chevron.down" : "chevron.right", action: toggle)
            }
            .accessibilityLabel(title + ", " + Format.count(count, "item"))
            .accessibilityValue(collapsed ? "Folded" : "Unfolded")
            .accessibilityHint(collapsed ? "Shows the items." : "Hides the items.")
            .accessibilityAddTraits(.isHeader)
    }
    private var label: some View {
        let face = HStack(spacing: Design.Space.s) {
            if let symbol { SymbolTile(symbol: symbol, tint: tint, scale: 0.86 * scale) }
            Text(title).font(.system(size: line * scale, weight: .bold)).foregroundStyle(.primary)
            FactChip(count.formatted(), tint: tint, value: Double(count))
            Image(systemName: "chevron.down").font(.caption.weight(.bold)).foregroundStyle(.secondary).rotationEffect(.degrees(collapsed ? -90 : 0))
                .motion(Design.Motion.quick, value: collapsed)
        }
        .padding(.leading, Design.Space.s).padding(.trailing, Design.Space.m).frame(minHeight: 40 * scale)
        return Group { if pin.pinned { face.floatingGlass() } else { face } }
            .motion(Design.Motion.fade, value: pin.pinned)
            .padding(.vertical, Design.Space.xs).contentShape(Rectangle()).contentShape(.hoverEffect, Capsule()).hoverEffect(.highlight)
    }
}

// MARK: Sizes

/// Sizes the layout and the tiles share, so no cell of a hundred thousand has to be measured.
enum TileMetrics {
    static let padding: CGFloat = 10
    static let spacing: CGFloat = 12
    static let inset: CGFloat = 16
    static let galleryGap: CGFloat = 2
    /// Folders are wider than high.
    static func pictureHeight(side: CGFloat, folders: Bool) -> CGFloat { ((side - padding * 2) * (folders ? 0.78 : 1)).rounded(.down) }
    /// The picture, two lines of name, the detail line and the location line, at the current text size.
    @MainActor static func tileHeight(side: CGFloat, folders: Bool, style: TileStyle, traits: UITraitCollection) -> CGFloat {
        func line(_ textStyle: UIFont.TextStyle) -> CGFloat { UIFont.preferredFont(forTextStyle: textStyle, compatibleWith: traits).lineHeight }
        var height = padding * 2 + pictureHeight(side: side, folders: folders)
        if !style.hidesStandardNames { height += Design.Space.s + line(.subheadline) * 2 + Design.Space.xs + line(.caption1) }
        if style.showsLocations { height += Design.Space.xxs + line(.caption2) }
        return ceil(height + 2)
    }
}
