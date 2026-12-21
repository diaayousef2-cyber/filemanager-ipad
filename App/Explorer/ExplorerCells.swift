import SwiftUI
import UIKit
import FileManagerCore

/// What one cell shows. Plain values: a cell redraws only when its own state changes.
struct ExplorerCellState {
    var entry: ExplorerEntry
    var style: TileStyle
    var selected: Bool
    var highlighted: Bool
    var cut: Bool
    var artwork: ExplorerEntry? = nil
    var subtitleOverride: String? = nil
    var tint: Color? = nil
}

/// An icon-view cell.
struct ExplorerArtworkImage: View {
    let entry: ExplorerEntry
    let artwork: ExplorerEntry?
    let style: TileStyle
    let model: AppModel
    var symbolSize: CGFloat = 38
    var body: some View {
        TileImage(entry: artwork ?? entry, style: style, model: model, symbolSize: symbolSize)
            .overlay(alignment: .bottomTrailing) {
                if entry.folder, let artwork, !artwork.folder { FolderArtworkBadge(symbolSize: symbolSize) }
            }
    }
}

struct ExplorerGridCell: View {
    let state: ExplorerCellState
    let model: AppModel
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: state.style.gallery ? Design.Radius.small : Design.Radius.tile + 4, style: .continuous)
        // Identity per item: a reused cell never shows the previous item's picture for a frame.
        FileTile(entry: state.entry, style: state.style, model: model, artwork: state.artwork, subtitleOverride: state.subtitleOverride).id(state.entry.id)
            .padding(state.style.gallery ? 0 : 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(shape.fill(state.selected && !state.style.gallery ? (state.tint ?? Design.accent).opacity(0.16) : Color.clear))
            .overlay(shape.strokeBorder(state.tint ?? Design.accent, lineWidth: state.highlighted || (state.selected && state.style.gallery) ? 3 : 0))
            .overlay(alignment: state.style.gallery ? .bottomTrailing : .topTrailing) {
                if state.style.selecting { SelectionMark(selected: state.selected).padding(state.style.gallery ? 6 : 10) }
            }
            .opacity(state.cut ? 0.5 : 1)
            .contentShape(shape)
            .hoverEffect(.lift)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(state.selected ? [.isButton, .isSelected] : .isButton)
            .accessibilityHint(state.entry.folder ? "Opens the folder." : "Opens the file.")
    }
}

/// A list-view row: small picture, name, details, and the location in Recently Deleted and search results.
struct ExplorerListRow: View {
    let state: ExplorerCellState
    let model: AppModel
    var body: some View {
        let entry = state.entry
        HStack(spacing: 14) {
            if state.style.selecting { SelectionMark(selected: state.selected) }
            ExplorerArtworkImage(entry: entry, artwork: state.artwork, style: state.style, model: model, symbolSize: 20).id(entry.id)
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: Design.Radius.control, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(state.style.displayName(entry)).foregroundStyle(.primary).lineLimit(1)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: Design.Space.s)
            if entry.folder && !state.style.selecting { Image(systemName: "chevron.forward").font(.caption.weight(.semibold)).foregroundStyle(.tertiary) }
        }
        .opacity(state.cut ? 0.5 : 1)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(entry.displayedName)
        .accessibilityValue(state.subtitleOverride ?? entry.accessibilityDetail)
        .accessibilityAddTraits(state.selected ? [.isButton, .isSelected] : .isButton)
    }
    private var subtitle: String {
        let entry = state.entry
        if let override = state.subtitleOverride { return override }
        var parts = [entry.secondaryLine]
        if let seconds = entry.duration { parts.append(PlayerTime.text(seconds)) }
        if !entry.inTrash { parts.append(entry.modified.formatted(date: .abbreviated, time: .shortened)) }
        if state.style.showsLocations, let location = entry.location { parts.append(location.isEmpty ? state.style.rootName : location) }
        return parts.joined(separator: " · ")
    }
}

/// A section header: kind or date, count, and a fold button.
struct ExplorerSectionHeader: View {
    let title: String
    let symbol: String?
    let count: Int
    let collapsed: Bool
    let list: Bool
    let toggle: () -> Void
    var body: some View {
        Button(action: toggle) { headerLabel }
        .buttonStyle(.plain)
        .background { if !list { Rectangle().fill(.bar).padding(.horizontal, -Design.Space.l) } }
        .hoverEffect(.highlight)
        .accessibilityLabel(title + ", \(count) " + (count == 1 ? "item" : "items"))
        .accessibilityValue(collapsed ? "Collapsed" : "Expanded")
        .accessibilityHint(collapsed ? "Shows the items." : "Hides the items.")
        .accessibilityAddTraits(.isHeader)
    }
    private var headerLabel: some View {
        HStack(spacing: Design.Space.s) {
            if let symbol {
                Image(systemName: symbol).font(.subheadline.weight(.semibold))
                    .foregroundStyle(Design.accent).frame(width: 22)
            }
            Text(title).font(.headline).foregroundStyle(.primary)
            Text(String(count)).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            Spacer(minLength: Design.Space.s)
            Image(systemName: "chevron.down").font(.caption.weight(.bold))
                .foregroundStyle(.secondary).rotationEffect(.degrees(collapsed ? -90 : 0))
        }
        .padding(.vertical, Design.Space.s)
        .padding(.horizontal, list ? 0 : Design.Space.s)
        .frame(minHeight: Design.Size.touch)
        .contentShape(Rectangle())
    }
}

// MARK: Context-menu preview

/// The long-press preview: the poster for pictures, videos, PDFs and documents, the opening
/// text of text files, an icon card otherwise. Built on demand; nothing is kept.
final class ItemPreviewController: UIHostingController<ItemPreview> {
    init(entry: ExplorerEntry, model: AppModel, scope: ExplorerPresentationScope) {
        super.init(rootView: ItemPreview(entry: entry, model: model, scope: scope))
        // Thumbnails are square; text shows a page of its start.
        preferredContentSize = entry.kind == .text ? CGSize(width: 420, height: 320) : CGSize(width: 384, height: 384)
    }
    @MainActor required dynamic init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

struct ItemPreview: View {
    let entry: ExplorerEntry
    @ObservedObject var model: AppModel
    let scope: ExplorerPresentationScope
    private var visible: Bool { scope.permitsInteraction(in: model) }
    @State private var image: UIImage?
    @State private var excerpt: String?
    var body: some View {
        ZStack {
            (visible ? Design.color(entry.kind).opacity(0.08) : Design.canvas)
            if !visible { Color.clear }
            else if let image { Image(uiImage: image).resizable().scaledToFill() }
            else if let excerpt {
                ScrollView { Text(excerpt).font(.system(.footnote, design: .monospaced)).frame(maxWidth: .infinity, alignment: .leading).padding(Design.Space.l) }
            } else {
                VStack(spacing: Design.Space.m) {
                    Image(systemName: entry.kind.symbol).font(.system(size: 56, weight: .light)).symbolRenderingMode(.hierarchical).foregroundStyle(Design.color(entry.kind))
                    Text(entry.name).font(.headline).multilineTextAlignment(.center).lineLimit(3)
                    Text(entry.secondaryLine).font(.subheadline).foregroundStyle(.secondary)
                }
                .padding(Design.Space.xl)
            }
        }
        .task(id: visible) {
            guard visible else { image = nil; excerpt = nil; return }
            await load()
        }
        .accessibilityHidden(!visible)
    }
    private func load() async {
        if entry.kind == .text {
            guard let file = try? await model.open(entry) else { return }
            defer { if let reader = file.reader { reader.revoke(); Task { await model.vault.release(reader) } } }
            guard visible, !Task.isCancelled else { return }
            let data = try? await BackgroundWork.run { try Self.prefix(file, count: 4_096) }
            if let data, visible, !Task.isCancelled { excerpt = String(decoding: data, as: UTF8.self) }
            return
        }
        // The tile's picture shows at once while the larger one is read.
        image = ThumbnailLoader.shared.placeholder(entry, session: scope.presentation)
        if let larger = await ThumbnailLoader.shared.image(for: entry, bucket: 768, model: model), visible, !Task.isCancelled { image = larger }
    }
    nonisolated static func prefix(_ file: OpenFile, count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        if let reader = file.reader { return try reader.read(offset: 0, count: min(count, Int(clamping: reader.size))) }
        guard let url = file.url else { return Data() }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try handle.read(upToCount: count) ?? Data()
    }
}
