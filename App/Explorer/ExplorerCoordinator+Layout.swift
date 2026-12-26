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
        if titled { section.boundarySupplementaryItems = [Self.sectionHeader(Self.headerScale(headerSize))] }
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
            return row(columns: fit.columns, width: side, height: TileMetrics.pictureHeight(side: side) + text + more, gap: gap)
        }
        let room = side - look.padding * 2 - 1
        var pictures: [Double] = [], texts: [Double] = []
        pictures.reserveCapacity(rows.count); texts.reserveCapacity(rows.count)
        for position in rows {
            let entry = shown.listing.items[position]
            pictures.append(TileMetrics.pictureHeight(side: side))
            texts.append(text + (names.width(state.style.displayName(entry), font) > room ? more : 0))
        }
        if let picture = pictures.first, let text = texts.first, !pictures.contains(where: { $0 != picture }), !texts.contains(where: { $0 != text }) {
            return row(columns: fit.columns, width: side, height: picture + text, gap: gap)
        }
        let places = TileRows(columns: fit.columns, gap: gap, pictures: pictures, texts: texts)
        return .custom(layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .absolute(max(1, places.height)))) { _ in
            places.tiles.map { NSCollectionLayoutGroupCustomItem(frame: CGRect(x: CGFloat($0.column) * (side + gap), y: $0.top, width: side, height: $0.height)) }
        }
    }
    static let measured = 1_500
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
    private static func sectionHeader(_ scale: CGFloat = 1) -> NSCollectionLayoutBoundarySupplementaryItem {
        NSCollectionLayoutBoundarySupplementaryItem(layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .estimated(48 * scale)),
                                                    elementKind: UICollectionView.elementKindSectionHeader, alignment: .top)
    }

    // MARK: What scrolling changes

    private var top: CGFloat { collectionView.contentOffset.y + collectionView.adjustedContentInset.top }
    /// Whether the big title has gone, and which files stand under the bar then.
    func followScroll() {
        guard resizing == nil else { return }
        let top = top
        let gone = titleGone(top), files = gone ? filesUnder(top) : nil
        guard header.gone != gone || gone && header.files != files else { return }
        // Not while SwiftUI is updating its views.
        if updating { DispatchQueue.main.async { [weak self] in self?.followScroll() } } else {
            header.gone = gone
            // As the name goes, its files go with it and are not taken away first.
            if gone { header.files = files }
        }
    }
    /// The last section whose own title has gone under the bar.
    private func filesUnder(_ top: CGFloat) -> HeaderTracker.Files? {
        for (index, section) in shown.map.sections.enumerated().reversed() where !section.rows.isEmpty {
            guard let info = section.info, info.title != nil, let kind = info.kind else { continue }
            guard let first = collectionView.collectionViewLayout.layoutAttributesForItem(at: IndexPath(item: 0, section: index))?.frame.minY,
                  first - topInset(of: index) <= top else { continue }
            return .init(title: title(of: info), symbol: info.symbol ?? kind.symbol, kind: kind, count: info.count)
        }
        return nil
    }
    func titleGone(_ top: CGFloat) -> Bool { top > ExplorerHeader.height(traits: collectionView.traitCollection, levels: 1) * 0.6 }
}

/// How wide names are, asked once for each name and size of text. Sections side by side may have tiles, and so letters, of
/// different sizes: each size keeps its own widths, or every layout would measure all names again.
@MainActor final class NameWidths {
    private struct Letters: Hashable { let style: UIFont.TextStyle, weight: UIFont.Weight, category: UIContentSizeCategory, legibility: UILegibilityWeight }
    private var fonts: [Letters: UIFont] = [:]
    private var widths: [UIFont: [String: CGFloat]] = [:]
    func font(_ look: TileLook, _ traits: UITraitCollection) -> UIFont {
        let letters = Letters(style: look.textStyle, weight: look.plain || look.name == .small ? .medium : .semibold, category: traits.preferredContentSizeCategory, legibility: traits.legibilityWeight)
        if let font = fonts[letters] { return font }
        // Another size of text for the whole iPad: the old letters are gone for good.
        if fonts.keys.contains(where: { $0.category != letters.category || $0.legibility != letters.legibility }) { fonts = [:]; widths = [:] }
        let made = UIFont.systemFont(ofSize: UIFont.preferredFont(forTextStyle: letters.style, compatibleWith: traits).pointSize, weight: letters.weight)
        fonts[letters] = made
        return made
    }
    func width(_ name: String, _ font: UIFont) -> CGFloat {
        if let known = widths[font]?[name] { return known }
        if widths[font]?.count ?? 0 > 20_000 { widths[font] = [:] }
        let width = ceil((name as NSString).size(withAttributes: [.font: font]).width)
        widths[font, default: [:]][name] = width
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
