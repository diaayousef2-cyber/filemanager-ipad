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
        let kind = info?.kind, fit = fit(section: index, wanted: laidSize, width: width)
        if let kind, inGallery(kind) { return gallerySection(kind: kind, titled: titled, fit: fit) }

        tileSides[state.gallery ? kind : nil] = fit.side
        // Folders by themselves are lower: they are drawn wider than high.
        let height = TileMetrics.tileHeight(side: fit.side, folders: state.gallery && kind == .folder, look: TileLook(side: fit.side), style: state.style, traits: environment.traitCollection)
        let section = grid(columns: fit.columns, width: fit.side, height: height, gap: TileLook.spacing(wanted: laidSize))
        // Room for a selected or pointed tile, which is a little larger than its frame.
        section.contentInsets = NSDirectionalEdgeInsets(top: titled ? 6 : Design.Space.s, leading: TileMetrics.inset, bottom: Design.Space.l, trailing: TileMetrics.inset)
        if titled { section.boundarySupplementaryItems = [Self.pinnedHeader(Self.headerScale(headerSize))] }
        return section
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
    /// Square pictures fill their cells and almost touch.
    private func gallerySection(kind: FileKind, titled: Bool, fit: TileFit) -> NSCollectionLayoutSection {
        let gap = TileMetrics.galleryGap, side = CGFloat(fit.side).rounded(.down)
        gallerySides[kind] = side
        let section = grid(columns: fit.columns, width: fit.side, height: side, gap: gap)
        section.contentInsets = NSDirectionalEdgeInsets(top: titled ? gap : gap * 2, leading: gap * 2, bottom: Design.Space.l, trailing: gap * 2)
        if titled { section.boundarySupplementaryItems = [Self.pinnedHeader(Self.headerScale(headerSize))] }
        return section
    }
    private func grid(columns: Int, width: CGFloat, height: CGFloat, gap: CGFloat) -> NSCollectionLayoutSection {
        let item = NSCollectionLayoutItem(layoutSize: .init(widthDimension: .absolute(width), heightDimension: .absolute(height)))
        let group = NSCollectionLayoutGroup.horizontal(layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .absolute(height)), repeatingSubitem: item, count: columns)
        group.interItemSpacing = .fixed(gap)
        let section = NSCollectionLayoutSection(group: group)
        section.interGroupSpacing = gap
        return section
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
    /// Which headers are held at the top, and whether the big title has gone.
    func followScroll() {
        let top = top
        for view in supplements.allObjects where view.section != nil && view.window != nil {
            let pinned = shown.layout == .grid && view.frame.minY <= top + 0.5 && top > 1
            if view.pin.pinned != pinned { view.pin.pinned = pinned }
        }
        let gone = top > ExplorerHeader.height(traits: collectionView.traitCollection, levels: 1) * 0.6
        if header.gone != gone { header.gone = gone }
    }
}

extension ExplorerCoordinator: UIScrollViewDelegate {
    /// Live tiles rest while the list moves fast.
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        followScroll()
        let now = CACurrentMediaTime(), offset = scrollView.contentOffset.y
        if let last = lastScroll, now > last.time { FlipbookClock.shared.scrolled(speed: abs(offset - last.offset) / (now - last.time)) }
        lastScroll = (offset, now)
    }
    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) { if !decelerate { warmSoon() } }
    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { warmSoon(); lastScroll = nil; FlipbookClock.shared.scrollingFast = false }
}
