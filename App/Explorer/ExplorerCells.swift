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
    /// Height of the picture in the icons view; nil for a square one.
    var pictureHeight: CGFloat? = nil
    /// The list is wide enough for columns.
    var columns = false
    var subtitle: String { subtitleOverride ?? entry.secondaryLine }
}

// MARK: Pictures

/// The picture of an item: its thumbnail, another file's chosen for it, or a drawing of what it is.
struct ExplorerArtworkImage: View {
    let entry: ExplorerEntry
    let artwork: ExplorerEntry?
    let style: TileStyle
    let model: AppModel
    var symbolSize: CGFloat = 38
    var tint: Color? = nil
    var targeted = false
    var body: some View {
        if let artwork {
            TileImage(entry: artwork, style: style, model: model, symbolSize: symbolSize)
                .overlay(alignment: .bottomTrailing) {
                    if entry.albumID != nil { PictureBadge(symbol: "rectangle.stack.fill", large: symbolSize > 24, tint: tint) }
                    else if entry.folder, !artwork.folder { FolderArtworkBadge(symbolSize: symbolSize) }
                }
                .clipShape(.rounded(symbolSize > 24 ? Design.Radius.tile : Design.Radius.control))
        } else if entry.albumID != nil {
            AlbumGlyph(tint: tint ?? Design.accent, smart: entry.childCount == nil)
        } else if entry.folder, entry.annotation?.folderArtwork == nil {
            FolderGlyph(tint: tint ?? Design.accent, symbol: FolderGlyph.symbol(for: entry), filled: (entry.childCount ?? 0) > 0, open: targeted)
                .motion(Design.Motion.lift, value: targeted)
        } else if !entry.folder, !ThumbnailLoader.supports(entry) {
            DocumentGlyph(kind: entry.kind, ext: entry.ext)
        } else {
            TileImage(entry: entry, style: style, model: model, symbolSize: symbolSize)
                .overlay(alignment: .bottomTrailing) { if entry.kind == .video, symbolSize > 24, !style.gallery { PictureBadge(symbol: "play.fill", large: true) } }
                .clipShape(.rounded(symbolSize > 24 ? Design.Radius.tile : Design.Radius.control))
        }
    }
}
/// What a picture stands for, in its corner.
private struct PictureBadge: View {
    let symbol: String
    let large: Bool
    var tint: Color?
    var body: some View {
        Image(systemName: symbol).font(large ? .footnote.weight(.semibold) : .system(size: 9, weight: .bold)).foregroundStyle(.white)
            .padding(large ? 8 : 4).background(tint?.opacity(0.9) ?? .black.opacity(0.45), in: Circle()).padding(large ? 6 : 2)
            .accessibilityHidden(true)
    }
}

// MARK: Icons

/// An icon-view cell. Two looks:
/// - Gallery (photos, GIFs and videos in their own sections): the picture fills the whole cell, cells almost touch,
///   and the name is small text on the picture (or hidden entirely).
/// - Standard (folders and documents): the picture, then the name and details centered under it.
struct ExplorerGridCell: View {
    let state: ExplorerCellState
    let model: AppModel
    var body: some View {
        let style = state.style, shape = RoundedRectangle(cornerRadius: style.gallery ? Design.Radius.small : Design.Radius.tile + 6, style: .continuous)
        let tint = state.tint ?? Design.accent
        Group { if style.gallery { GalleryTile(state: state, model: model) } else { StandardTile(state: state, model: model) } }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background { if !style.gallery { shape.fill(tint.opacity(state.targeted ? 0.22 : state.selected ? 0.15 : 0)) } }
            .overlay {
                if style.gallery, state.selected { shape.fill(.white.opacity(0.18)) }
                shape.strokeBorder(tint, lineWidth: state.highlighted || state.targeted || (state.selected && style.gallery) ? 3 : 0)
            }
            .overlay(alignment: style.gallery ? .bottomTrailing : .topTrailing) {
                if style.selecting { SelectionMark(selected: state.selected).padding(style.gallery ? 6 : 8).arrives(scale: 0.5) }
            }
            .opacity(state.cut ? 0.45 : 1)
            .scaleEffect(state.targeted ? 1.04 : 1)
            .contentShape(shape).contentShape(.hoverEffect, shape).hoverEffect(.lift)
            .motion(Design.Motion.quick, value: [state.selected, state.highlighted, state.targeted, style.selecting, state.cut])
            // Identity per item: a reused cell never shows the previous item's picture, or a change from its state.
            .id(state.entry.id)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(state.entry.displayedName)
            .accessibilityValue(state.subtitleOverride ?? state.entry.accessibilityDetail)
            .accessibilityAddTraits(state.selected ? [.isButton, .isSelected] : .isButton)
            .accessibilityHint(style.selecting ? "Selects it." : state.entry.albumID != nil ? "Opens the album." : state.entry.folder ? "Opens the folder." : "Opens the file.")
    }
}

private struct StandardTile: View {
    let state: ExplorerCellState
    let model: AppModel
    var body: some View {
        let entry = state.entry, style = state.style
        VStack(spacing: Design.Space.xxs) {
            ExplorerArtworkImage(entry: entry, artwork: state.artwork, style: style, model: model, tint: state.tint, targeted: state.targeted)
                .frame(height: state.pictureHeight ?? style.imageHeight)
                .padding(.bottom, Design.Space.xs)
            if !style.hidesStandardNames {
                Text(style.displayName(entry)).font(.subheadline.weight(.medium)).lineLimit(2).multilineTextAlignment(.center).foregroundStyle(.primary)
                Text(state.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            if style.showsLocations {
                Label(entry.location.map { $0.isEmpty ? style.rootName : $0 } ?? " ", systemImage: "folder").labelStyle(.titleOnly).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
        }
        .padding(TileMetrics.padding)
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
                .frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 3) {
                Text(state.style.displayName(entry)).foregroundStyle(.primary).lineLimit(1).truncationMode(.middle)
                if let line { Text(line).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer(minLength: Design.Space.s)
            if state.columns { columns }
            if entry.folder && !state.style.selecting { Image(systemName: "chevron.forward").font(.caption.weight(.semibold)).foregroundStyle(.tertiary) }
        }
        .frame(minHeight: Design.Size.touch)
        .opacity(state.cut ? 0.45 : 1)
        .contentShape(Rectangle())
        .motion(Design.Motion.quick, value: [state.style.selecting, state.selected, state.targeted])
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
    let count: Int
    let collapsed: Bool
    let list: Bool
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
            if let symbol { Image(systemName: symbol).font(.subheadline.weight(.semibold)).foregroundStyle(Design.accent) }
            Text(title).font(.headline).foregroundStyle(.primary)
            RollingText(count).font(.subheadline).foregroundStyle(.secondary)
            Image(systemName: "chevron.down").font(.caption.weight(.bold)).foregroundStyle(.secondary).rotationEffect(.degrees(collapsed ? -90 : 0))
                .motion(Design.Motion.quick, value: collapsed)
        }
        .padding(.horizontal, Design.Space.m).frame(minHeight: 36)
        return Group { if pin.pinned { face.floatingGlass() } else { face } }
            .motion(Design.Motion.fade, value: pin.pinned)
            .padding(.vertical, Design.Space.xs).contentShape(Rectangle()).contentShape(.hoverEffect, Capsule()).hoverEffect(.highlight)
    }
}

// MARK: Sizes

/// Sizes the layout and the tiles share, so no cell of a hundred thousand has to be measured.
enum TileMetrics {
    static let padding: CGFloat = 8
    static let spacing: CGFloat = 8
    static let inset: CGFloat = 12
    static let galleryGap: CGFloat = 2
    /// Folders are wider than high.
    static func pictureHeight(side: CGFloat, folders: Bool) -> CGFloat { ((side - padding * 2) * (folders ? 0.8 : 1)).rounded(.down) }
    /// The picture, two lines of name, the detail line and the location line, at the current text size.
    @MainActor static func tileHeight(side: CGFloat, folders: Bool, style: TileStyle, traits: UITraitCollection) -> CGFloat {
        func line(_ textStyle: UIFont.TextStyle) -> CGFloat { UIFont.preferredFont(forTextStyle: textStyle, compatibleWith: traits).lineHeight }
        var height = padding * 2 + pictureHeight(side: side, folders: folders) + Design.Space.xs
        if !style.hidesStandardNames { height += Design.Space.xxs + line(.subheadline) * 2 + Design.Space.xxs + line(.caption1) }
        if style.showsLocations { height += Design.Space.xxs + line(.caption2) }
        return ceil(height + 2)
    }
}
