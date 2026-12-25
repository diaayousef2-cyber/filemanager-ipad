import SwiftUI
import UIKit
import FileManagerCore

/// Sizes and places: fixed sizes for every tile, so nothing across a hundred thousand rows is measured.
extension ExplorerCoordinator {
    func makeLayout() -> UICollectionViewCompositionalLayout {
        let layout = UICollectionViewCompositionalLayout { [weak self] index, environment in self?.section(index, environment: environment) }
        layout.configuration = layoutConfiguration()
        return layout
    }
    /// The big title above all sections.
    func layoutConfiguration() -> UICollectionViewCompositionalLayoutConfiguration {
        let configuration = UICollectionViewCompositionalLayoutConfiguration()
        let traits = collectionView?.traitCollection ?? UITraitCollection.current
        func item(_ height: CGFloat, _ kind: String, _ alignment: NSRectAlignment) -> NSCollectionLayoutBoundarySupplementaryItem {
            NSCollectionLayoutBoundarySupplementaryItem(layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .estimated(height)), elementKind: kind, alignment: alignment)
        }
        configuration.boundarySupplementaryItems = [item(ExplorerHeader.height(traits: traits, levels: model.source.path.count), Self.titleKind, .top)]
        return configuration
    }

    private func section(_ index: Int, environment: NSCollectionLayoutEnvironment) -> NSCollectionLayoutSection? {
        guard shown.map.sections.indices.contains(index) else { return nil }
        let width = environment.container.effectiveContentSize.width
        layoutWidth = width
        let info = shown.map.sections[index].info, titled = info?.title != nil
        if shown.layout == .list { return listSection(first: index == 0, titled: titled, environment: environment) }
        let fit = laidFit(section: index, width: width), inset = sideInset(of: index), gap = TileSizing.gap(fit, width: width, inset: inset)
        let group: NSCollectionLayoutGroup
        if info?.kind.map(inGallery) == true { group = row(columns: fit.columns, width: fit.side, height: CGFloat(fit.side).rounded(.down), gap: gap) }
        else { group = tiles(in: index, fit: fit, gap: gap, traits: environment.traitCollection) }
        let section = NSCollectionLayoutSection(group: group)
        section.interGroupSpacing = gap
        section.contentInsets = NSDirectionalEdgeInsets(top: topInset(of: index), leading: inset, bottom: Design.Space.l, trailing: inset)
        if titled { section.boundarySupplementaryItems = [Self.pinnedHeader(Self.headerScale(headerSize))] }
        return section
    }
    /// From the title of a section, or the section above, to its tiles. Room for a selected tile, a little larger than its frame.
    func topInset(of index: Int) -> CGFloat {
        guard shown.map.sections.indices.contains(index) else { return 0 }
        let info = shown.map.sections[index].info, titled = info?.title != nil
        if info?.kind.map(inGallery) == true { return TileMetrics.galleryGap * (titled ? 1 : 2) }
        return titled ? 6 : Design.Space.s
    }
    func sideInset(of index: Int) -> CGFloat {
        shown.map.sections.indices.contains(index) && shown.map.sections[index].info?.kind.map(inGallery) == true ? TileMetrics.galleryGap * 2 : TileMetrics.inset
    }
    /// Cards under each other as high as they need to be: one group for each row where all are alike, else one for the section.
    private func tiles(in index: Int, fit: TileFit, gap: CGFloat, traits: UITraitCollection) -> NSCollectionLayoutGroup {
        let rows = shown.map.sections[index].rows, look = TileLook(side: fit.side), side = CGFloat(fit.side)
        let font = names.font(look, traits), text = TileMetrics.textHeight(look: look, style: state.style, traits: traits, lines: 1), more = ceil(font.lineHeight)
        // Beyond this many the names are not measured: each tile has room for two lines.
        guard rows.count <= Self.measured else {
            return row(columns: fit.columns, width: side, height: TileMetrics.pictureHeight(side: side, share: roomForPicture(in: index), look: look) + text + more, gap: gap)
        }
        let room = side - look.padding * 2 - (look.plain ? 0 : Design.Space.xs * 2) - 1
        var pictures: [Double] = [], texts: [Double] = []
        pictures.reserveCapacity(rows.count); texts.reserveCapacity(rows.count)
        for position in rows {
            let entry = shown.listing.items[position]
            pictures.append(TileMetrics.pictureHeight(side: side, share: TileMetrics.share(entry, artwork: shown.listing.artwork[entry.id]), look: look))
            texts.append(text + (!state.style.hidesStandardNames && names.width(state.style.displayName(entry), font) > room ? more : 0))
        }
        if let picture = pictures.first, let text = texts.first, !pictures.contains(where: { $0 != picture }), !texts.contains(where: { $0 != text }) {
            return row(columns: fit.columns, width: side, height: picture + text, gap: gap)
        }
        let places = TileRows(columns: fit.columns, gap: gap, pictures: pictures, texts: texts)
        return .custom(layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .absolute(max(1, places.height)))) { _ in
            places.tiles.map { NSCollectionLayoutGroupCustomItem(frame: CGRect(x: CGFloat($0.column) * (side + gap), y: $0.top, width: side, height: $0.height)) }
        }
    }
    private static let measured = 1_500
    /// In a long section every tile is equally high: what a picture may take of it, for its width.
    func roomForPicture(in index: Int) -> CGFloat {
        guard shown.map.sections.indices.contains(index), shown.map.sections[index].rows.count > Self.measured else { return .infinity }
        return state.gallery && shown.map.sections[index].info?.kind == .folder ? TileMetrics.folderShare : 1
    }
    /// Photos, GIFs and videos in sections of their own.
    func inGallery(_ kind: FileKind) -> Bool { state.gallery && (kind == .image || kind == .video) }
    /// How many tiles of a wanted size stand beside each other in a section, and how wide they become. The one answer
    /// for the layout and for everything that has to know it beforehand.
    func fit(section index: Int, wanted: Double, width: CGFloat) -> TileFit {
        guard shown.map.sections.indices.contains(index) else { return TileFit(width: width, wanted: wanted, spacing: 0, inset: 0) }
        let section = shown.map.sections[index]
        return fit(section.info?.kind, count: section.rows.count, wanted: wanted, width: width)
    }
    func fit(_ kind: FileKind?, count: Int, wanted: Double, width: CGFloat) -> TileFit {
        if let kind, inGallery(kind) {
            // With large video tiles, videos are about one and a half times as large.
            let gap = TileMetrics.galleryGap
            return TileFit(width: width, wanted: wanted * (kind == .video && state.largeVideos ? 1.5 : 1), spacing: gap, inset: gap * 2)
        }
        return TileFit.filling(count, width: width, wanted: wanted, spacing: TileLook.spacing(wanted: wanted), inset: TileMetrics.inset)
    }
    private func row(columns: Int, width: CGFloat, height: CGFloat, gap: CGFloat) -> NSCollectionLayoutGroup {
        let item = NSCollectionLayoutItem(layoutSize: .init(widthDimension: .absolute(width), heightDimension: .absolute(height)))
        let group = NSCollectionLayoutGroup.horizontal(layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .absolute(height)), repeatingSubitem: item, count: columns)
        group.interItemSpacing = .fixed(gap)
        return group
    }
    private func listSection(first: Bool, titled: Bool, environment: NSCollectionLayoutEnvironment) -> NSCollectionLayoutSection {
        var list = UICollectionLayoutListConfiguration(appearance: .insetGrouped)
        list.backgroundColor = .clear
        list.headerMode = titled ? .supplementary : .none
        list.trailingSwipeActionsConfigurationProvider = { [weak self] indexPath in self?.swipeActions(indexPath, leading: false) }
        list.leadingSwipeActionsConfigurationProvider = { [weak self] indexPath in self?.swipeActions(indexPath, leading: true) }
        // Lines start where the names do.
        list.separatorConfiguration.bottomSeparatorInsets = NSDirectionalEdgeInsets(top: 0, leading: Design.Space.l + 62, bottom: 0, trailing: 0)
        let section = NSCollectionLayoutSection.list(using: list, layoutEnvironment: environment)
        if !titled { section.contentInsets.top = first ? Design.Space.s : 0 }
        return section
    }
    private static func pinnedHeader(_ scale: CGFloat = 1) -> NSCollectionLayoutBoundarySupplementaryItem {
        let item = NSCollectionLayoutBoundarySupplementaryItem(layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .estimated(48 * scale)),
                                                               elementKind: UICollectionView.elementKindSectionHeader, alignment: .top)
        item.pinToVisibleBounds = true
        return item
    }

    // MARK: What scrolling changes

    private var top: CGFloat { collectionView.contentOffset.y + collectionView.adjustedContentInset.top }
    /// Which headers are held at the top, and whether the big title has gone. While the size changes `drawSized` knows better.
    func followScroll() {
        guard resizing == nil else { return }
        let top = top
        for view in supplements.allObjects where view.window != nil { if let section = view.section { pin(view, holdsTitle(section)) } }
        let gone = titleGone(top)
        guard header.gone != gone else { return }
        // Not while SwiftUI is updating its views.
        if updating { DispatchQueue.main.async { [weak self] in self?.followScroll() } } else { header.gone = gone }
    }
    /// A title's own place is above the line it is held at, asked of its rows: where the title is now changes only later.
    func holdsTitle(_ section: Int) -> Bool {
        guard shown.layout == .grid, top > 1, shown.map.sections.indices.contains(section), !shown.map.sections[section].rows.isEmpty,
              let first = collectionView.collectionViewLayout.layoutAttributesForItem(at: IndexPath(item: 0, section: section))?.frame.minY,
              let height = supplements.allObjects.first(where: { $0.section == section && $0.window != nil })?.bounds.height else { return false }
        return first - topInset(of: section) - height < top - 0.5
    }
    func pin(_ view: ExplorerSupplement, _ pinned: Bool) { if view.pin.pinned != pinned { view.pin.pinned = pinned } }
    func titleGone(_ top: CGFloat) -> Bool { top > ExplorerHeader.height(traits: collectionView.traitCollection, levels: 1) * 0.6 }
}

/// How wide names are, asked once for each name and size of text.
@MainActor final class NameWidths {
    private var font: UIFont?
    private var key = ""
    private var widths: [String: CGFloat] = [:]
    func font(_ look: TileLook, _ traits: UITraitCollection) -> UIFont {
        let next = "\(look.textStyle.rawValue)|\(traits.preferredContentSizeCategory.rawValue)|\(traits.legibilityWeight.rawValue)"
        if next == key, let font { return font }
        let plain = UIFont.preferredFont(forTextStyle: look.textStyle, compatibleWith: traits)
        let made = UIFont.systemFont(ofSize: plain.pointSize, weight: look.plain || look.name == .small ? .medium : .semibold)
        key = next; font = made; widths = [:]
        return made
    }
    func width(_ name: String, _ font: UIFont) -> CGFloat {
        if let known = widths[name] { return known }
        if widths.count > 20_000 { widths = [:] }
        let width = ceil((name as NSString).size(withAttributes: [.font: font]).width)
        widths[name] = width
        return width
    }
}

extension ExplorerCoordinator: UIScrollViewDelegate {
    /// Live tiles rest while the list moves fast.
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        // Tiles that change size move the list under them; nobody scrolls.
        guard resizing == nil else { lastScroll = nil; return }
        followScroll()
        let now = CACurrentMediaTime(), offset = scrollView.contentOffset.y
        if let last = lastScroll, now > last.time { FlipbookClock.shared.scrolled(speed: abs(offset - last.offset) / (now - last.time)) }
        lastScroll = (offset, now)
    }
    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) { if !decelerate { warmSoon() } }
    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { warmSoon(); lastScroll = nil; FlipbookClock.shared.scrollingFast = false }
}
