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
    /// It is being dragged: its place shows, not it.
    var lifted = false
    /// What the tile leaves away and how it is rounded at its size.
    var look = TileLook(side: TileSize.usual)
    /// Height of the picture in the icons view; nil for a square one.
    var pictureHeight: CGFloat? = nil
    /// The list is wide enough for columns.
    var columns = false
    /// A file dragged rows would share a new folder with.
    var joining: Bool { targeted && !entry.folder }
    var subtitle: String { subtitleOverride ?? entry.secondaryLine }
    /// Of the tile's corners.
    var radius: CGFloat { style.gallery ? Design.Radius.small : look.radius }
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
    /// Of the picture's corners; nil for those of its size.
    var radius: CGFloat? = nil
    /// The part of the height a drawn page takes.
    var pageHeight: CGFloat = 1
    var body: some View {
        if entry.folder {
            PeekReader(entry, model: model, active: !style.obscured, reads: style.presentationVisible) { peek in
                FolderArtwork(entry: entry, artwork: artwork, peek: peek, style: style, model: model, symbolSize: symbolSize, tint: tint, targeted: targeted)
            }
        } else if let artwork { picture(artwork) }
        else if !ThumbnailLoader.supports(entry) { DocumentGlyph(kind: entry.kind, ext: entry.ext).containerRelativeShare(pageHeight) }
        else {
            picture(entry)
                .overlay(alignment: .bottomTrailing) { if entry.kind == .video, symbolSize > 24, !style.gallery { PictureBadge(symbol: "play.fill", large: true) } }
        }
    }
    private func picture(_ shown: ExplorerEntry) -> some View {
        TileImage(entry: shown, style: style, model: model, symbolSize: symbolSize).clipShape(.rounded(radius ?? (symbolSize > 24 ? Design.Radius.control + 2 : Design.Radius.control - 2)))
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
    /// A color to try out, in place of the folder's own.
    var tone: FolderTone?
    /// Of a chosen picture's corners; nil for a part of its size.
    var radius: CGFloat?
    /// The part of the width a drawn folder takes.
    var folderWidth: CGFloat = 1
    var body: some View {
        if let album = entry.albumID {
            if let artwork, model.playlists.first(where: { $0.id == album })?.cover != nil {
                ChosenCover(entry: artwork, tint: tint ?? Design.color(FolderTone.standard), album: true, open: targeted, radius: radius, style: style, model: model)
            } else { AlbumStack(tint: tint ?? Design.color(FolderTone.standard), smart: entry.childCount == nil, peek: peek, cover: artwork, open: targeted, radius: radius, style: style, model: model) }
        } else {
            let look = tone.map { FolderLook(entry, tone: $0) } ?? FolderLook(entry, model: model), filled = (entry.childCount ?? 0) > 0
            if artwork != nil || entry.annotation?.folderArtwork != nil {
                ChosenCover(entry: artwork ?? entry, tint: look.tint, open: targeted, radius: radius, style: style, model: model)
            } else {
                FolderPicture(look: look, peek: peek, filled: filled, open: targeted, share: folderWidth, style: style, model: model)
            }
        }
    }
}
private extension View {
    /// In the middle of its place, taking only this part of the height.
    func containerRelativeShare(_ share: CGFloat) -> some View {
        GeometryReader { bounds in frame(width: bounds.size.width, height: bounds.size.height * share).frame(maxWidth: .infinity, maxHeight: .infinity) }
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
        let style = state.style, radius = state.radius, small = state.look.side < 112, shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let tint = state.tint ?? Design.accent, marked = state.highlighted || state.targeted || state.selected
        Group {
            if style.gallery { GalleryTile(state: state, model: model) }
            else if state.entry.folder { FolderTile(state: state, model: model) }
            else { DocumentTile(state: state, model: model) }
        }
        .opacity(state.lifted ? 0 : 1)
        .overlay {
            if state.lifted { LiftedPlace(radius: radius).transition(.opacity) }
            if style.gallery, state.selected, !state.lifted { shape.fill(tint.opacity(0.22)) }
            shape.strokeBorder(tint, lineWidth: marked && !state.lifted ? 3 : 0)
        }
        .overlay { if state.joining { JoinSign(tint: tint, side: small ? 44 : 64).arrives(scale: 0.4) } }
        .overlay(alignment: style.gallery ? .bottomTrailing : .topTrailing) {
            if style.selecting || state.selected { SelectionMark(selected: state.selected, onPicture: true).scaleEffect(small ? 0.85 : style.gallery ? 1 : 1.2).padding(small ? 2 : style.gallery ? 6 : 12).arrives(scale: 0.5) }
        }
        .opacity(state.cut ? 0.45 : 1)
        .scaleEffect(state.targeted ? 1.05 : state.selected && style.gallery ? 0.95 : 1)
        .contentShape(shape).contentShape(.hoverEffect, shape).hoverEffect(.lift)
        .motion(Design.Motion.lift, value: [state.selected, state.highlighted, state.targeted, style.selecting, state.cut, state.lifted])
        // Identity per item: a reused cell never shows the previous item's picture, or a change from its state.
        .id(state.entry.id)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(state.entry.displayedName)
        .accessibilityValue(state.subtitleOverride ?? state.entry.accessibilityDetail)
        .accessibilityAddTraits(state.selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityHint(style.selecting ? "Selects it." : state.entry.albumID != nil ? "Opens the album." : state.entry.folder ? "Opens the folder." : "Opens the file.")
    }
}

/// A folder or album: the picture chosen for it, or drawn, with its newest pictures looking out.
private struct FolderTile: View {
    let state: ExplorerCellState
    let model: AppModel
    var body: some View {
        let entry = state.entry
        PeekReader(entry, model: model, active: !state.style.obscured, reads: state.style.presentationVisible) { peek in
            TileCard(state: state) {
                FolderArtwork(entry: entry, artwork: state.artwork, peek: peek, style: state.style, model: model, tint: state.tint, targeted: state.targeted,
                              radius: state.look.radius, folderWidth: TileMetrics.folderWidth)
            }
        }
    }
}
private struct DocumentTile: View {
    let state: ExplorerCellState
    let model: AppModel
    var body: some View {
        TileCard(state: state) {
            ExplorerArtworkImage(entry: state.entry, artwork: state.artwork, style: state.style, model: model, tint: state.tint, targeted: state.targeted,
                                 radius: state.look.radius, pageHeight: TileMetrics.pageHeight)
        }
    }
}
/// A tile: its picture from edge to edge, the name and one fact below.
private struct TileCard<Picture: View>: View {
    let state: ExplorerCellState
    @ViewBuilder let picture: Picture
    var body: some View {
        let entry = state.entry, style = state.style, look = state.look
        let marked = state.selected || state.targeted
        VStack(alignment: .leading, spacing: 0) {
            picture.frame(maxWidth: .infinity).frame(height: state.pictureHeight ?? style.imageHeight)
            VStack(alignment: look.plain ? .center : .leading, spacing: Design.Space.xxs) {
                Text(style.displayName(entry)).font(look.font).lineLimit(2).foregroundStyle(Color.primary)
                if look.showsFact {
                    Text(state.subtitle).monospacedDigit().lineLimit(1).contentTransition(.numericText()).font(.caption).foregroundStyle(Color.secondary)
                }
                if style.showsLocations, look.showsFact {
                    Text(entry.location.map { $0.isEmpty ? style.rootName : $0 } ?? " ").font(.caption2).foregroundStyle(Color.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
            .multilineTextAlignment(look.plain ? .center : .leading)
            .padding(.horizontal, look.padding).padding(.top, TileMetrics.nameTop(look))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: look.plain ? .top : .topLeading)
        }
        .padding(.bottom, look.padding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        // Nothing lies under a tile until it is chosen or about to take what is dragged.
        .background { if marked { RoundedRectangle.rounded(look.radius).fill((state.tint ?? Design.accent).opacity(0.2)) } }
    }
}

extension TileLook {
    /// The style of the name, one step smaller with every step of the tiles.
    var font: Font {
        switch name {
        case .tiny: .caption2.weight(.medium)
        case .small: .caption.weight(.medium)
        case .medium: .footnote.weight(.semibold)
        case .full: .subheadline.weight(.semibold)
        }
    }
    var textStyle: UIFont.TextStyle {
        switch name { case .tiny: .caption2; case .small: .caption1; case .medium: .footnote; case .full: .subheadline }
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
                if !style.hideNames, state.look.side >= 96 {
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
                    let small = state.look.side < 96
                    HStack(spacing: 4) { Image(systemName: "play.fill"); if !small { LengthLabel(entry: entry, style: style, model: model) } }
                        .font(.caption2.weight(.bold)).foregroundStyle(.white)
                        .padding(.horizontal, small ? 4 : 6).padding(.vertical, 3).background(.black.opacity(0.4), in: Capsule()).padding(small ? 3 : 5)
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
    /// Room for the longest date with its time ("Sep 30, 2026 at 10:45 PM"), at any text size.
    @ScaledMetric(relativeTo: .subheadline) private var dateWidth: CGFloat = 188
    var body: some View {
        let entry = state.entry
        HStack(spacing: 14) {
            if state.style.selecting { SelectionMark(selected: state.selected).arrives(x: -16, scale: 0.6) }
            ExplorerArtworkImage(entry: entry, artwork: state.artwork, style: state.style, model: model, symbolSize: 20, tint: state.tint, targeted: state.targeted)
                .frame(width: 48, height: 44)
                .overlay { if state.joining { JoinSign(tint: state.tint ?? Design.accent, side: 36).arrives(scale: 0.4) } }
                .scaleEffect(state.targeted ? 1.2 : 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(state.style.displayName(entry)).fontWeight(entry.folder ? .semibold : .medium).foregroundStyle(.primary).lineLimit(1).truncationMode(.middle)
                if let line { Text(line).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer(minLength: Design.Space.s)
            if state.columns { columns }
            if entry.folder || state.columns, !state.style.selecting {
                // Beside columns every row keeps its room, so that they stand under each other.
                Image(systemName: "chevron.forward").font(.caption.weight(.semibold)).foregroundStyle(.tertiary).opacity(entry.folder ? 1 : 0).accessibilityHidden(true)
            }
        }
        .frame(minHeight: Design.Size.touch)
        .opacity(state.lifted ? 0 : state.cut ? 0.45 : 1)
        .overlay { if state.lifted { LiftedPlace(radius: Design.Radius.control).transition(.opacity) } }
        .contentShape(Rectangle())
        .motion(Design.Motion.quick, value: [state.style.selecting, state.selected, state.lifted]).motion(Design.Motion.lift, value: state.targeted)
        .id(entry.id)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(entry.displayedName)
        .accessibilityValue(state.subtitleOverride ?? entry.accessibilityDetail)
        .accessibilityAddTraits(state.selected ? [.isButton, .isSelected] : .isButton)
    }
    private var columns: some View {
        let entry = state.entry
        return HStack(spacing: Design.Space.l) {
            Text(Self.date(entry.deleted ?? entry.modified)).frame(width: dateWidth, alignment: .leading)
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

/// A section header: kind, count, and folding. It scrolls away with its rows; the bar then names them (`FilesSign`).
struct ExplorerSectionHeader: View {
    let title: String
    let symbol: String?
    var tint = Design.accent
    let count: Int
    let collapsed: Bool
    let list: Bool
    /// Grows with the tiles under it.
    var scale: CGFloat = 1
    /// How far in the header itself stands already.
    var inset: CGFloat = 0
    @ScaledMetric(relativeTo: .headline) private var line: CGFloat = 18
    var select: (() -> Void)? = nil
    let toggle: () -> Void
    var body: some View {
        Button(action: toggle) { label }
            .buttonStyle(.pressCard)
            // Its symbol begins at the edge of the tiles, in every section at the same place; the capsule reaches out from there.
            .padding(.horizontal, list ? 0 : TileMetrics.inset - Design.Space.s - inset)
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
        return face
            .motion(Design.Motion.settle, value: scale)
            .padding(.vertical, Design.Space.xs).contentShape(Rectangle()).contentShape(.hoverEffect, Capsule()).hoverEffect(.highlight)
    }
}

// MARK: Sizes

/// Sizes the layout and the tiles share, so no cell of a hundred thousand has to be measured.
enum TileMetrics {
    static let inset: CGFloat = 16
    static let galleryGap: CGFloat = 2
    /// The picture of every item is a square as wide as its tile, so that all stand in line. Pictures fill it; what is
    /// drawn (a folder, a document) stands in it at its own size.
    static func pictureHeight(side: CGFloat) -> CGFloat { max(1, side.rounded(.down)) }
    /// How much of the square a drawn folder and a document take.
    static let folderWidth: CGFloat = 0.88, pageHeight: CGFloat = 0.86
    static func nameTop(_ look: TileLook) -> CGFloat { look.showsFact ? 6 : Design.Space.xs }
    /// Everything but the picture, for a name of so many lines: the margins, the name, the detail line and the location line, at the current text size.
    static func textHeight(look: TileLook, style: TileStyle, traits: UITraitCollection, lines: Int) -> CGFloat {
        func line(_ textStyle: UIFont.TextStyle) -> CGFloat { ceil(UIFont.preferredFont(forTextStyle: textStyle, compatibleWith: traits).lineHeight) }
        var height = look.padding + nameTop(look) + line(look.textStyle) * CGFloat(lines) + (look.showsFact ? Design.Space.xxs + line(.caption1) : 0)
        if style.showsLocations, look.showsFact { height += Design.Space.xxs + line(.caption2) }
        return ceil(height + 1)
    }
}
