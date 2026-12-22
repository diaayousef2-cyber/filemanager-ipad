import SwiftUI
import UIKit
import UniformTypeIdentifiers
import FileManagerCore

extension UTType {
    /// In-app drag payload: an item identifier. Never offered to other apps.
    static let fileManagerItem = UTType(exportedAs: "local.personal.filemanager.item")
}

/// Everything the collection shows, as values. Built from the model on every SwiftUI update;
/// the coordinator compares it with the previous one and does only the work that changed.
struct ExplorerCollectionState {
    var listing = ExplorerListing()
    var layout = ExplorerLayout.grid
    var style = TileStyle()
    var selection: Set<String> = []
    var highlighted: String?
    var cut: Set<String> = []
    var collapsed: Set<String> = []
    /// Shows the library controls below the root listing.
    var isLibraryRoot = false
    /// The public top level: a finger held on empty space makes taps pick folders instead of opening them.
    var holdPicks = false
    /// Nothing to list: the empty state shows behind the list (and moves with it during a swipe back).
    var showsEmpty = false
    /// Photos, GIFs and videos show as a gallery in their own sections (icons view, grouped by kind).
    var gallery = false
    /// Gallery videos are about twice as wide.
    var largeVideos = false
    /// Changes when another folder, collection or library is shown (no animation, back to top).
    var context = ""
}

/// The explorer's icons and list views: a `UICollectionView` with a diffable data source and
/// compositional layouts. Arrangement happens off the main actor (`ExplorerListing`); here a
/// changed listing costs one snapshot, and nothing on the main actor grows with the item count
/// while scrolling. Cells host SwiftUI content and receive plain values, so they never observe
/// the whole app model.
struct ExplorerCollectionView: UIViewRepresentable {
    let model: AppModel
    let state: ExplorerCollectionState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.thumbnailPlaybackVisible) private var presentationVisible
    func makeCoordinator() -> ExplorerCoordinator { ExplorerCoordinator(model: model) }
    func makeUIView(context: Context) -> ExplorerContainer { context.coordinator.makeView() }
    func updateUIView(_ view: ExplorerContainer, context: Context) {
        var presentation = state
        presentation.style.presentationVisible = presentationVisible
        context.coordinator.update(presentation, reduceMotion: reduceMotion)
    }
    static func dismantleUIView(_ view: ExplorerContainer, coordinator: ExplorerCoordinator) { coordinator.tearDown() }
}

/// Keyboard and Edit-menu handling: ⌘C, ⌘X, ⌘V and ⌘A reach the explorer through the responder
/// chain only when no text field is first responder. Space previews, letters jump to names.
final class ExplorerUICollectionView: UICollectionView {
    weak var coordinator: ExplorerCoordinator?
    override var canBecomeFirstResponder: Bool { true }
    /// The explorer takes first responder only for Edit commands from a hardware keyboard; UIKit
    /// would otherwise raise the on-screen keyboard for it (seen with every menu that opened).
    private let noKeyboard = UIView(frame: .zero)
    override var inputView: UIView? { noKeyboard }
    override var inputAccessoryView: UIView? { nil }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil, !(UIResponder.currentFirst is UITextInput) { becomeFirstResponder() }
    }
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        switch action {
        case #selector(copy(_:)), #selector(cut(_:)), #selector(delete(_:)): return coordinator?.hasTargets == true
        case #selector(paste(_:)): return coordinator?.model.canPaste == true || coordinator?.model.canPasteFromSystem == true
        case #selector(selectAll(_:)): return coordinator?.model.visible.isEmpty == false
        default: return super.canPerformAction(action, withSender: sender)
        }
    }
    override func copy(_ sender: Any?) { coordinator?.copyTargets(cut: false) }
    override func cut(_ sender: Any?) { coordinator?.copyTargets(cut: true) }
    override func paste(_ sender: Any?) {
        guard let model = coordinator?.model else { return }
        // In-app items first; otherwise an image, link or text from another app becomes a file.
        if model.canPaste { model.paste() } else if model.canPasteFromSystem { model.pasteFromClipboard() }
    }
    /// ⌘Z and ⇧⌘Z for file operations, only while the explorer has the keyboard: a text field
    /// keeps its own Undo.
    override var keyCommands: [UIKeyCommand]? {
        let undo = UIKeyCommand(title: coordinator?.model.undoTitle ?? "Undo", action: #selector(undoFileOperation), input: "z", modifierFlags: .command)
        let redo = UIKeyCommand(title: coordinator?.model.redoTitle ?? "Redo", action: #selector(redoFileOperation), input: "z", modifierFlags: [.command, .shift])
        undo.wantsPriorityOverSystemBehavior = true; redo.wantsPriorityOverSystemBehavior = true
        return [undo, redo]
    }
    @objc private func undoFileOperation() { coordinator?.model.undo() }
    @objc private func redoFileOperation() { coordinator?.model.redo() }
    override func delete(_ sender: Any?) { coordinator?.deleteTargets() }
    override func selectAll(_ sender: Any?) { coordinator?.model.selectAll() }
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if let key = presses.first?.key, coordinator?.handle(key) == true { return }
        super.pressesBegan(presses, with: event)
    }
}

extension UIResponder {
    private static weak var found: UIResponder?
    /// The current first responder, found by sending an action with no target.
    static var currentFirst: UIResponder? {
        found = nil
        UIApplication.shared.sendAction(#selector(UIResponder.reportFirstResponder), to: nil, from: nil, for: nil)
        return found
    }
    @objc private func reportFirstResponder() { UIResponder.found = self }
}

@MainActor final class ExplorerCoordinator: NSObject, UICollectionViewDelegate, UICollectionViewDataSourcePrefetching, UICollectionViewDragDelegate, UICollectionViewDropDelegate {
    let model: AppModel
    private(set) var state = ExplorerCollectionState()
    private var collectionView: ExplorerUICollectionView!
    private(set) var dataSource: UICollectionViewDiffableDataSource<String, String>!
    private var sectionInfo: [String: ExplorerSection] = [:]
    private var appliedRevision = -1
    private var appliedLayout: ExplorerLayout?
    private var appliedCollapsed: Set<String> = []
    private var appliedContext: String?
    private var appliedItemCount = 0
    private var scrolledHighlight: String?
    private struct PrefetchLease {
        let entry: ExplorerEntry
        let bucket: Int
        let token: ThumbnailLoader.Token
    }
    // UIKit cancels by original coordinates, not by the item currently there.
    // Transfer visible leases to actual cell objects so diffs cannot detach a neighbor.
    private var prefetchTokens: [IndexPath: PrefetchLease] = [:]
    private var displayedPrefetch: [ObjectIdentifier: PrefetchLease] = [:]
    /// Picture sides of the gallery sections (photos, videos), from the last layout pass.
    private var gallerySides: [FileKind: CGFloat] = [:]
    private var lastScroll: (offset: CGFloat, time: CFTimeInterval)?
    private var reduceMotion = false
    /// True between the start and end of a two-finger paint selection.
    private var painting = false
    var dropActive = false
    private var typed = ""
    private var typedAt = Date.distantPast
    private var pinchBase: Double?
    /// The media file both fingers of a spread landed on, and its tile's size.
    private var spreadEntry: (entry: ExplorerEntry, tile: CGSize)?
    /// The picture a spread opened: it follows the fingers (moved and sized by them) until they
    /// lift, and closes if they come back together. Meanwhile the list neither scrolls, resizes its
    /// tiles nor starts selecting.
    private var spreading: (id: UUID, tile: CGSize)?
    /// A spread opened a picture: the list takes these fingers for nothing else until they lift.
    private var spreadHold = false
    /// iPadOS may start its two-finger selection even when told not to: while these fingers may
    /// still spread a picture, it selects nothing and the list stays as it is.
    private var selectionRefused = false
    /// The fingers came back together (letting go would close the picture).
    private var spreadClosing = false
    private weak var watcher: FingerWatcher?
    private let pinchDelegate = SimultaneousGestures()
    private var swipe: FolderSwipe?
    /// Listings as they looked when they were left, newest last, for a swipe back to show. Snapshot views
    /// (no drawing on the CPU), a few at most, and never across a lock or a change of library.
    private var pictures: [(context: String, view: UIView, scrollY: CGFloat)] = []
    /// A finger is held on empty space at the public top level: taps pick folders.
    private var holding = false

    /// The video, audio, photo or GIF under both fingers where they went down, if they share one:
    /// noted the moment the second finger lands, before any gesture of the list moves.
    fileprivate func noteFingers(_ points: [CGPoint]) {
        guard spreading == nil else { return }
        guard points.count == 2, !collectionView.isEditing, !model.selecting,
              let first = collectionView.indexPathForItem(at: points[0]), first == collectionView.indexPathForItem(at: points[1]),
              let entry = entry(at: first), MediaStage.supported(entry), !entry.inTrash,
              let cell = collectionView.layoutAttributesForItem(at: first)?.frame else { spreadEntry = nil; return }
        spreadEntry = (entry, cell.size)
    }
    fileprivate func fingersLifted() { spreadEntry = nil; spreadHold = false; selectionRefused = false }

    /// Fingers on one media file that are not clearly moving together (a swipe selects).
    private var spreadPossible: Bool {
        if spreading != nil || spreadHold { return true }
        guard spreadEntry != nil else { return false }
        guard let motion = watcher?.motion() else { return true }
        return !(motion.travel >= 8 && motion.travel > abs(motion.spread) * 1.5)
    }
    private static let rootFooterKind = "explorer.rootFooter"

    init(model: AppModel) { self.model = model }

    // MARK: Setup

    func makeView() -> ExplorerContainer {
        let container = ExplorerContainer(frame: .zero)
        container.backgroundColor = .systemGroupedBackground
        let view = ExplorerUICollectionView(frame: .zero, collectionViewLayout: makeLayout())
        view.coordinator = self
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(view)
        // No shortcut bar either: the explorer has nothing to type.
        view.inputAssistantItem.leadingBarButtonGroups = []
        view.inputAssistantItem.trailingBarButtonGroups = []
        // Opaque (the explorer's canvas), so the enclosing folder stays hidden beneath it until a swipe moves it.
        view.backgroundColor = .systemGroupedBackground
        let empty = UIHostingConfiguration { ExplorerEmptyOverlay().environmentObject(self.model) }.margins(.all, 0).makeContentView()
        empty.isHidden = true
        view.backgroundView = empty
        view.alwaysBounceVertical = true
        view.keyboardDismissMode = .onDrag
        view.allowsMultipleSelection = true
        view.allowsSelectionDuringEditing = true
        view.allowsMultipleSelectionDuringEditing = true
        view.allowsFocus = true
        view.selectionFollowsFocus = false
        view.remembersLastFocusedIndexPath = true
        view.isSpringLoaded = true
        view.dragInteractionEnabled = true
        view.delegate = self
        view.prefetchDataSource = self
        view.dragDelegate = self
        view.dropDelegate = self
        view.accessibilityIdentifier = "explorer.items"
        let refresh = UIRefreshControl()
        refresh.addAction(UIAction { [weak self, weak refresh] _ in
            guard let self else { return }
            Task { await self.model.refresh(); refresh?.endRefreshing() }
        }, for: .valueChanged)
        view.refreshControl = refresh
        // The pinch runs beside the list's own pans (scrolling, selecting): otherwise whichever
        // started first blocked it, and a spread on a file only sometimes opened a picture.
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
        pinchDelegate.allowed = { [weak self] in self.map { $0.spreadEntry != nil || $0.spreading != nil } ?? false }
        pinch.delegate = pinchDelegate
        view.addGestureRecognizer(pinch)
        // Watches where two fingers land without taking part (both on one media file: a spread
        // opens it as a looping picture, and the list neither resizes nor starts selecting).
        let watcher = FingerWatcher(coordinator: self)
        view.addGestureRecognizer(watcher); self.watcher = watcher
        view.addGestureRecognizer(HoldWatcher(coordinator: self))
        collectionView = view
        configureDataSource()
        let swipe = FolderSwipe(target: { [weak self] in
            self?.model.swipeBackTarget.map { FolderSwipe.Target(context: $0.context) }
        }, allowed: { [weak self] in
            guard let self else { return false }
            return self.currentRows && !self.model.obscured && !self.model.unlockPrompt && self.state.style.presentationVisible && !self.model.selecting && !self.holding && !self.painting && self.spreading == nil && !self.spreadHold
        }, picture: { [weak self] context, size in
            guard let self else { return nil }
            if let still = self.pictures.last(where: { $0.context == context })?.view,
               abs(still.bounds.width - size.width) < 1, abs(still.bounds.height - size.height) < 1 { return still }
            // A resize, restored workspace, deep link or returning from a movie can
            // discard the GPU snapshot. Render real, bounded folder contents instead.
            guard let key = self.model.parentPageKey, key.context == context else { return nil }
            return UIHostingConfiguration {
                FolderBackUnderlay(model: self.model, pages: self.model.folderBackPages, key: key,
                                   style: self.state.style, layout: self.state.layout)
            }.margins(.all, 0).makeContentView()
        }, go: { [weak self] in self?.model.swipeBack() })
        swipe.attach(to: container, list: view)
        self.swipe = swipe
        return container
    }
    func tearDown() {
        pictures = []
        swipe?.clear()
        stopPrefetching()
    }
    private func stopPrefetching() {
        for lease in prefetchTokens.values { ThumbnailLoader.shared.detach(lease.token) }
        for lease in displayedPrefetch.values { ThumbnailLoader.shared.detach(lease.token) }
        prefetchTokens.removeAll(); displayedPrefetch.removeAll()
    }

    private func configureDataSource() {
        let grid = UICollectionView.CellRegistration<UICollectionViewCell, String> { [weak self] cell, _, id in self?.configureGrid(cell, id) }
        let row = UICollectionView.CellRegistration<UICollectionViewListCell, String> { [weak self] cell, _, id in self?.configureRow(cell, id) }
        dataSource = UICollectionViewDiffableDataSource<String, String>(collectionView: collectionView) { [weak self] view, indexPath, id in
            if self?.state.layout == .list { return view.dequeueConfiguredReusableCell(using: row, for: indexPath, item: id) }
            return view.dequeueConfiguredReusableCell(using: grid, for: indexPath, item: id)
        }
        let header = UICollectionView.SupplementaryRegistration<UICollectionViewCell>(elementKind: UICollectionView.elementKindSectionHeader) { [weak self] view, _, indexPath in
            self?.configureHeader(view, section: indexPath.section)
        }
        let rootFooter = UICollectionView.SupplementaryRegistration<UICollectionViewCell>(elementKind: Self.rootFooterKind) { [weak self] view, _, _ in
            guard let self else { return }
            view.contentConfiguration = UIHostingConfiguration { LibraryRootFooter().environmentObject(self.model) }.margins(.all, 0)
        }
        dataSource.supplementaryViewProvider = { view, kind, indexPath in
            switch kind {
            case Self.rootFooterKind: return view.dequeueConfiguredReusableSupplementary(using: rootFooter, for: indexPath)
            default: return view.dequeueConfiguredReusableSupplementary(using: header, for: indexPath)
            }
        }
    }

    // MARK: Layout

    private func makeLayout() -> UICollectionViewCompositionalLayout {
        let layout = UICollectionViewCompositionalLayout { [weak self] index, environment in
            self?.section(index, environment: environment)
        }
        layout.configuration = layoutConfiguration()
        return layout
    }
    private func layoutConfiguration() -> UICollectionViewCompositionalLayoutConfiguration {
        let configuration = UICollectionViewCompositionalLayoutConfiguration()
        if state.isLibraryRoot {
            let footer = NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .estimated(state.layout == .list ? 92 : state.style.imageHeight + 90))
            configuration.boundarySupplementaryItems = [NSCollectionLayoutBoundarySupplementaryItem(layoutSize: footer, elementKind: Self.rootFooterKind, alignment: .bottom)]
        }
        return configuration
    }
    private func hasHeader(_ index: Int) -> Bool {
        guard let id = dataSource?.sectionIdentifier(for: index) else { return false }
        return sectionInfo[id]?.title != nil
    }
    private func section(_ index: Int, environment: NSCollectionLayoutEnvironment) -> NSCollectionLayoutSection {
        let header = hasHeader(index)
        if state.layout == .list {
            var list = UICollectionLayoutListConfiguration(appearance: .insetGrouped)
            list.backgroundColor = .clear
            list.headerMode = header ? .supplementary : .none
            list.trailingSwipeActionsConfigurationProvider = { [weak self] indexPath in self?.swipeActions(indexPath, leading: false) }
            list.leadingSwipeActionsConfigurationProvider = { [weak self] indexPath in self?.swipeActions(indexPath, leading: true) }
            let section = NSCollectionLayoutSection.list(using: list, layoutEnvironment: environment)
            if !header { section.contentInsets.top = index == 0 ? Design.Space.m : 0 }
            return section
        }
        let kind = dataSource.sectionIdentifier(for: index).flatMap { sectionInfo[$0]?.kind }
        if state.gallery, let kind, kind == .image || kind == .video {
            return gallerySection(kind: kind, header: header, environment: environment)
        }
        let style = state.style
        let spacing = Design.Space.m, inset = Design.Space.l
        let available = max(1, environment.container.effectiveContentSize.width - inset * 2)
        let columns = max(1, Int((available + spacing) / (CGFloat(style.tileSize) + spacing)))
        let height = Self.tileHeight(style, traits: environment.traitCollection)
        let item = NSCollectionLayoutItem(layoutSize: NSCollectionLayoutSize(widthDimension: .fractionalWidth(1 / CGFloat(columns)), heightDimension: .absolute(height)))
        let group = NSCollectionLayoutGroup.horizontal(layoutSize: NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .absolute(height)),
                                                       repeatingSubitem: item, count: columns)
        group.interItemSpacing = .fixed(spacing)
        let section = NSCollectionLayoutSection(group: group)
        section.interGroupSpacing = spacing
        section.contentInsets = NSDirectionalEdgeInsets(top: header ? Design.Space.xs : inset, leading: inset, bottom: inset, trailing: inset)
        if header { section.boundarySupplementaryItems = [Self.pinnedHeader()] }
        return section
    }
    /// Photos, GIFs and videos: square pictures fill their cells and almost touch (2-point gaps).
    /// With large video tiles, videos are about one and a half times as large.
    private func gallerySection(kind: FileKind, header: Bool, environment: NSCollectionLayoutEnvironment) -> NSCollectionLayoutSection {
        let gap = Self.galleryGap, inset = Self.galleryGap * 2
        let available = max(1, environment.container.effectiveContentSize.width - inset * 2)
        let video = kind == .video
        let target = CGFloat(state.style.tileSize) * (video && state.largeVideos ? 1.5 : 1)
        let columns = max(1, Int((available + gap) / (target + gap)))
        let width = (available - gap * CGFloat(columns - 1)) / CGFloat(columns)
        let height = width.rounded(.down)
        gallerySides[kind] = height
        let item = NSCollectionLayoutItem(layoutSize: NSCollectionLayoutSize(widthDimension: .absolute(width), heightDimension: .absolute(height)))
        let group = NSCollectionLayoutGroup.horizontal(layoutSize: NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .absolute(height)),
                                                       repeatingSubitem: item, count: columns)
        group.interItemSpacing = .fixed(gap)
        let section = NSCollectionLayoutSection(group: group)
        section.interGroupSpacing = gap
        section.contentInsets = NSDirectionalEdgeInsets(top: header ? gap : inset, leading: inset, bottom: Design.Space.m, trailing: inset)
        if header { section.boundarySupplementaryItems = [Self.pinnedHeader()] }
        return section
    }
    static let galleryGap: CGFloat = 2
    private static func pinnedHeader() -> NSCollectionLayoutBoundarySupplementaryItem {
        let size = NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .estimated(44))
        let item = NSCollectionLayoutBoundarySupplementaryItem(layoutSize: size, elementKind: UICollectionView.elementKindSectionHeader, alignment: .top)
        item.pinToVisibleBounds = true
        return item
    }
    /// Fixed standard-tile height (no self-sizing across 100,000 items): padding, picture, two
    /// name lines, the detail line and the location line, at the current text size.
    static func tileHeight(_ style: TileStyle, traits: UITraitCollection) -> CGFloat {
        let padding: CGFloat = 6
        func line(_ textStyle: UIFont.TextStyle) -> CGFloat { UIFont.preferredFont(forTextStyle: textStyle, compatibleWith: traits).lineHeight }
        // Picture, its bottom padding, then the stack (spacing xs): two name lines, details, location.
        var height = padding * 2 + style.imageHeight + Design.Space.xs * 2 + line(.subheadline) * 2 + Design.Space.xs + line(.caption1)
        if style.showsLocations { height += Design.Space.xs + line(.caption2) }
        return ceil(height + 4)
    }

    // MARK: Cells

    /// SwiftUI may not yet have updated UIKit when a second tap is delivered.
    var currentRows: Bool { state.listing.context == state.context && model.listingContext == state.context }
    func entry(at indexPath: IndexPath) -> ExplorerEntry? {
        guard currentRows, let id = dataSource.itemIdentifier(for: indexPath) else { return nil }
        return state.listing.entry(id)
    }
    private func cellState(_ entry: ExplorerEntry) -> ExplorerCellState {
        var style = state.style
        style.gallery = state.gallery && state.layout == .grid && (entry.kind == .image || entry.kind == .video)
        style.pictureSide = state.layout == .list ? 44 : (style.gallery ? gallerySides[entry.kind] ?? CGFloat(style.tileSize) : style.imageHeight)
        return ExplorerCellState(entry: entry, style: style, selected: state.selection.contains(entry.id),
                          highlighted: state.highlighted == entry.id, cut: state.cut.contains(entry.id))
    }
    private func configureGrid(_ cell: UICollectionViewCell, _ id: String) {
        guard let entry = state.listing.entry(id) else { cell.contentConfiguration = nil; return }
        let value = cellState(entry), model = model
        cell.contentConfiguration = UIHostingConfiguration { ExplorerGridCell(state: value, model: model) }.margins(.all, 0)
        cell.backgroundConfiguration = .clear()
        cell.accessibilityIdentifier = "item." + entry.name
    }
    private func configureRow(_ cell: UICollectionViewListCell, _ id: String) {
        guard let entry = state.listing.entry(id) else { cell.contentConfiguration = nil; return }
        let value = cellState(entry), model = model
        cell.contentConfiguration = UIHostingConfiguration { ExplorerListRow(state: value, model: model) }
            .margins(.horizontal, Design.Space.l).margins(.vertical, Design.Space.s)
        var background = UIBackgroundConfiguration.listCell()
        background.backgroundColor = value.selected || value.highlighted ? UIColor(Design.accent.opacity(0.14)) : .secondarySystemGroupedBackground
        cell.backgroundConfiguration = background
        cell.accessibilityIdentifier = "item." + entry.name
    }
    private func configureHeader(_ view: UICollectionViewCell, section: Int) {
        guard let id = dataSource.sectionIdentifier(for: section), let info = sectionInfo[id], let title = info.title else { view.contentConfiguration = nil; return }
        let collapsed = state.collapsed.contains(id), model = model, list = state.layout == .list
        view.contentConfiguration = UIHostingConfiguration {
            ExplorerSectionHeader(title: title, symbol: info.symbol, count: info.count, collapsed: collapsed, list: list) { model.toggleSection(id) }
        }.margins(.horizontal, list ? 4 : 2).margins(.vertical, 0)
    }
    /// Refreshes visible cells and headers in place, without a snapshot.
    private func reconfigureVisible() {
        for indexPath in collectionView.indexPathsForVisibleItems {
            guard let cell = collectionView.cellForItem(at: indexPath), let id = dataSource.itemIdentifier(for: indexPath) else { continue }
            if let row = cell as? UICollectionViewListCell { configureRow(row, id) } else { configureGrid(cell, id) }
        }
        for indexPath in collectionView.indexPathsForVisibleSupplementaryElements(ofKind: UICollectionView.elementKindSectionHeader) {
            if let view = collectionView.supplementaryView(forElementKind: UICollectionView.elementKindSectionHeader, at: indexPath) as? UICollectionViewCell {
                configureHeader(view, section: indexPath.section)
            }
        }
    }

    // MARK: Updates

    func update(_ new: ExplorerCollectionState, reduceMotion: Bool) {
        let old = state
        let snapshotBoundary = old.style.session != new.style.session || Self.library(old.context) != Self.library(new.context)
        let presentationHidden = new.style.obscured || !new.style.presentationVisible
        // Snapshot the old live cells *before* replacing their state, hiding the root
        // footer, or invalidating their layout. Arrangement of the next page is async.
        if !snapshotBoundary, !presentationHidden, !old.style.obscured, old.style.presentationVisible,
           old.context != new.context, old.context == appliedContext, old.listing.context == old.context {
            keepPicture(of: old.context)
        }
        state = new
        // Keep the real parent underlay during an interactive Back, never the previous
        // folder's tappable cells or an incorrect empty-state caption under a new title.
        collectionView.isHidden = new.listing.context != new.context
        if !(prefetchTokens.isEmpty && displayedPrefetch.isEmpty), new.style.obscured || !new.style.presentationVisible ||
            old.context != new.context || old.style.session != new.style.session {
            stopPrefetching()
        }
        self.reduceMotion = reduceMotion
        if !painting, collectionView.isEditing != new.style.selecting { collectionView.isEditing = new.style.selecting }
        // Covered or locked: no snapshot of a listing outlives what it showed.
        if snapshotBoundary || presentationHidden {
            if !pictures.isEmpty { pictures = [] }
            swipe?.clear()
        } else if old.context != new.context {
            // Navigator changes before a newly-arranged listing can arrive.
            // Abort third-context overlays without waiting for a disk browse.
            swipe?.navigating(to: new.context)
        }
        // Picking ended elsewhere (the passcode screen came up): the list scrolls again; the model has
        // already cleared its picks, and is not changed during a view update.
        if !new.holdPicks, holding { endHold(clearingPicks: false) }
        collectionView.backgroundView?.isHidden = !new.showsEmpty
        let layoutChanged = appliedLayout != new.layout
        let rootChanged = old.isLibraryRoot != new.isLibraryRoot
        let geometryChanged = old.style.tileSize != new.style.tileSize || old.style.hideNames != new.style.hideNames
            || old.style.showsLocations != new.style.showsLocations || rootChanged || old.largeVideos != new.largeVideos || old.gallery != new.gallery
        if rootChanged || (new.isLibraryRoot && old.layout != new.layout),
           let layout = collectionView.collectionViewLayout as? UICollectionViewCompositionalLayout {
            layout.configuration = layoutConfiguration()
        }
        if geometryChanged && !layoutChanged { collectionView.collectionViewLayout.invalidateLayout() }
        guard !collectionView.isHidden else { return }
        if layoutChanged || appliedRevision != new.listing.revision || appliedCollapsed != new.collapsed || (rootChanged && new.listing.sections.isEmpty) {
            applySnapshot(forceReload: layoutChanged)
        } else if old.style != new.style || old.gallery != new.gallery || old.selection != new.selection || old.highlighted != new.highlighted || old.cut != new.cut {
            reconfigureVisible()
        }
        scrollToHighlight()
    }

    /// Applies the listing. Big or unrelated changes reload without diffing; small edits in the
    /// same place animate. Every visible cell and header is configured again.
    private func applySnapshot(forceReload: Bool) {
        let listing = state.listing
        sectionInfo = Dictionary(listing.sections.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var snapshot = NSDiffableDataSourceSnapshot<String, String>()
        // Identifiers are unique by construction; a duplicate would crash the data source, so
        // a damaged listing is cleaned here rather than trusted.
        let unique = listing.index.count == listing.items.count
        var seen = Set<String>()
        var seenSections = Set<String>()
        for section in listing.sections where seenSections.insert(section.id).inserted {
            snapshot.appendSections([section.id])
            guard !state.collapsed.contains(section.id), section.range.lowerBound >= 0, section.range.upperBound <= listing.items.count else { continue }
            let ids = listing.items[section.range].map(\.id)
            snapshot.appendItems(unique ? ids : ids.filter { seen.insert($0).inserted }, toSection: section.id)
        }
        // Keep the root footer available in an empty library.
        if snapshot.sectionIdentifiers.isEmpty, state.isLibraryRoot { snapshot.appendSections(["root.empty"]) }
        // Keep still-valid work across ordinary refreshes. Comparing these few
        // original positions directly is bounded; don't copy a huge section per check.
        if !prefetchTokens.isEmpty {
            for (position, lease) in prefetchTokens {
                if unique, !forceReload, snapshot.numberOfSections == listing.sections.count,
                   listing.sections.indices.contains(position.section) {
                    let section = listing.sections[position.section]
                    if !state.collapsed.contains(section.id), section.range.lowerBound >= 0, position.item >= 0, position.item < section.range.count,
                       section.range.upperBound <= listing.items.count {
                        let updated = listing.items[section.range.lowerBound + position.item]
                        if updated == lease.entry, cellState(updated).style.bucket == lease.bucket { continue }
                    }
                }
                releasePrefetch(position)
            }
        }
        // Navigation state can move before the published values. Only actual
        // destination rows may dismiss a swipe's parent underlay.
        let displayed = state.context
        let contextChanged = appliedContext != displayed
        let large = snapshot.numberOfItems > 5_000 || appliedItemCount > 5_000
        let reload = forceReload || contextChanged || large || appliedRevision < 0
        appliedRevision = listing.revision
        appliedLayout = state.layout
        appliedCollapsed = state.collapsed
        appliedContext = displayed
        appliedItemCount = snapshot.numberOfItems
        if forceReload { collectionView.collectionViewLayout.invalidateLayout() }
        if reload {
            dataSource.applySnapshotUsingReloadData(snapshot)
            if contextChanged, state.highlighted == nil {
                let top = collectionView.adjustedContentInset.top
                var y = -top
                if let previous = pictures.last(where: { $0.context == displayed }), previous.scrollY > 0 {
                    collectionView.layoutIfNeeded()
                    let bottom = max(-top, collectionView.contentSize.height - collectionView.bounds.height + collectionView.adjustedContentInset.bottom)
                    y = min(bottom, max(-top, previous.scrollY - top))
                }
                collectionView.setContentOffset(CGPoint(x: 0, y: y), animated: false)
            }
            if contextChanged, displayed == state.context { swipe?.listingShown(displayed) }
            return
        }
        dataSource.apply(snapshot, animatingDifferences: !reduceMotion)
        // Cells and headers keep their identity across a diff; their contents may have changed.
        reconfigureVisible()
    }

    /// Keeps how the listing being left looks, for a swipe back to it. Pictures never cross libraries.
    private func keepPicture(of context: String) {
        if pictures.first.map({ Self.library($0.context) != Self.library(state.context) }) == true { pictures = [] }
        guard Self.library(context) == Self.library(state.context), !state.style.obscured, collectionView.window != nil,
              collectionView.bounds.width > 40, collectionView.bounds.height > 40,
              let still = collectionView.snapshotView(afterScreenUpdates: false) else { return }
        still.isUserInteractionEnabled = false
        pictures.removeAll { $0.context == context }
        pictures.append((context, still, max(0, collectionView.contentOffset.y + collectionView.adjustedContentInset.top)))
        if pictures.count > 6 { pictures.removeFirst(pictures.count - 6) }
    }
    /// The library part of a listing context (see `AppModel.listingContext`).
    private static func library(_ context: String) -> Substring { context.prefix { $0 != "|" } }

    private func scrollToHighlight() {
        guard let id = state.highlighted else { scrolledHighlight = nil; return }
        guard scrolledHighlight != id, let indexPath = dataSource.indexPath(for: id) else { return }
        scrolledHighlight = id
        collectionView.scrollToItem(at: indexPath, at: .centeredVertically, animated: !reduceMotion)
    }

    // MARK: Selection and opening

    func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool {
        !selectionRefused && (collectionView.isEditing || dropActive)
    }
    func collectionView(_ collectionView: UICollectionView, performPrimaryActionForItemAt indexPath: IndexPath) {
        // While a finger holds empty space, taps pick folders (see `HoldWatcher`) and open nothing.
        guard !holding, !collectionView.isEditing, !model.selecting, let entry = entry(at: indexPath) else { return }
        collectionView.becomeFirstResponder()
        model.navigate(entry)
    }
    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        guard let entry = entry(at: indexPath) else { return }
        if collectionView.isEditing {
            if painting { model.addSelection(entry) }
            else { model.toggleSelection(entry); collectionView.deselectItem(at: indexPath, animated: false) }
        } else {
            // Spring-loaded folder while dragging.
            collectionView.deselectItem(at: indexPath, animated: false)
            if entry.folder { model.openFolder(entry) }
        }
    }
    func collectionView(_ collectionView: UICollectionView, didDeselectItemAt indexPath: IndexPath) {
        guard painting, let entry = entry(at: indexPath) else { return }
        model.removeSelection(entry.id)
    }
    /// Two fingers select by moving together. On one media file, fingers moving apart (or back
    /// together) spread it into a picture instead, and once a spread opened one, nothing selects
    /// until the fingers lift.
    func collectionView(_ collectionView: UICollectionView, shouldBeginMultipleSelectionInteractionAt indexPath: IndexPath) -> Bool {
        if spreading != nil || spreadHold || holding { return false }
        // The fingers as the list's own two-finger pan sees them, in case it asks before the
        // watcher heard of them.
        if spreadEntry == nil, let pan = collectionView.gestureRecognizers?.first(where: { $0 is UIPanGestureRecognizer && $0.numberOfTouches == 2 }) {
            noteFingers((0..<2).map { pan.location(ofTouch: $0, in: collectionView) })
        }
        // On one media file: only fingers clearly moving together (a swipe) select; anything
        // like a spread is left to the pinch.
        return !spreadPossible
    }
    func collectionView(_ collectionView: UICollectionView, didBeginMultipleSelectionInteractionAt indexPath: IndexPath) {
        if spreadPossible {
            selectionRefused = true
            if collectionView.isEditing, !model.selecting { collectionView.isEditing = false }
            return
        }
        // Selecting now: these fingers no longer spread a picture.
        spreadEntry = nil
        painting = true
        collectionView.isEditing = true
        if !model.selecting { model.selecting = true }
    }
    func collectionViewDidEndMultipleSelectionInteraction(_ collectionView: UICollectionView) {
        selectionRefused = false
        painting = false
        for indexPath in collectionView.indexPathsForSelectedItems ?? [] { collectionView.deselectItem(at: indexPath, animated: false) }
    }
    func collectionView(_ collectionView: UICollectionView, shouldSpringLoadItemAt indexPath: IndexPath, with context: UISpringLoadedInteractionContext) -> Bool {
        guard let entry = entry(at: indexPath), entry.folder, !entry.inTrash else { return false }
        return !model.dragging.contains(entry.id)
    }

    // MARK: Prefetching

    func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        guard !state.style.obscured, state.style.presentationVisible else { return }
        for path in indexPaths {
            guard let entry = entry(at: path) else { continue }
            let bucket = cellState(entry).style.bucket
            if let existing = prefetchTokens[path] {
                if existing.entry == entry, existing.bucket == bucket { continue }
                releasePrefetch(path)
            }
            guard prefetchTokens.count < 32,
                  let token = ThumbnailLoader.shared.prefetch(entry, bucket: bucket, model: model) else { continue }
            prefetchTokens[path] = PrefetchLease(entry: entry, bucket: bucket, token: token)
        }
    }
    func collectionView(_ collectionView: UICollectionView, cancelPrefetchingForItemsAt indexPaths: [IndexPath]) {
        for path in indexPaths { releasePrefetch(path) }
    }
    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        let owner = ObjectIdentifier(cell)
        if let retired = displayedPrefetch.removeValue(forKey: owner) { ThumbnailLoader.shared.detach(retired.token) }
        guard let lease = prefetchTokens.removeValue(forKey: indexPath) else { return }
        if dataSource.itemIdentifier(for: indexPath) == lease.entry.id { displayedPrefetch[owner] = lease }
        else { ThumbnailLoader.shared.detach(lease.token) }
    }
    func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        if let lease = displayedPrefetch.removeValue(forKey: ObjectIdentifier(cell)) { ThumbnailLoader.shared.detach(lease.token) }
    }
    private func releasePrefetch(_ position: IndexPath) {
        if let lease = prefetchTokens.removeValue(forKey: position) { ThumbnailLoader.shared.detach(lease.token) }
    }

    // MARK: Scrolling speed

    /// Live tiles rest while the list moves fast.
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        let now = CACurrentMediaTime(), offset = scrollView.contentOffset.y
        if let last = lastScroll, now > last.time { FlipbookClock.shared.scrolled(speed: abs(offset - last.offset) / (now - last.time)) }
        lastScroll = (offset, now)
    }
    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { lastScroll = nil; FlipbookClock.shared.scrollingFast = false }

    // MARK: Context menus

    private final class ContextItem: NSObject, NSCopying {
        let entry: ExplorerEntry
        let scope: ExplorerPresentationScope
        let folder: String
        init(_ entry: ExplorerEntry, scope: ExplorerPresentationScope, folder: String) {
            self.entry = entry; self.scope = scope; self.folder = folder
        }
        nonisolated func copy(with zone: NSZone? = nil) -> Any { self }
    }
    private func current(_ item: ContextItem) -> Bool {
        guard currentRows, item.scope.permitsInteraction(in: model), state.style.presentationVisible, state.context == item.folder,
              let live = state.listing.entry(item.entry.id) else { return false }
        return ExplorerSelectionWitness(live) == ExplorerSelectionWitness(item.entry)
    }

    func collectionView(_ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath], point: CGPoint) -> UIContextMenuConfiguration? {
        guard let first = indexPaths.first, let entry = entry(at: first) else { return nil }
        let targets = indexPaths.count > 1 ? indexPaths.compactMap { self.entry(at: $0) } : model.targets(entry)
        let item = ContextItem(entry, scope: .current(model), folder: state.context)
        guard state.style.session == item.scope.presentation, current(item) else { return nil }
        let model = model
        return UIContextMenuConfiguration(identifier: item, previewProvider: { [weak self] in
            guard self?.current(item) == true else { return nil }
            return ItemPreviewController(entry: entry, model: model, scope: item.scope)
        }, actionProvider: { [weak self] _ in
            guard self?.current(item) == true else { return nil }
            return ItemMenuBuilder.menu(model: model, entry: entry, targets: targets) { [weak self] in
                guard let self, self.current(item) else { return false }
                return targets.allSatisfy { old in
                    guard let updated = self.state.listing.entry(old.id) else { return false }
                    return ExplorerSelectionWitness(old) == ExplorerSelectionWitness(updated)
                }
            }
        })
    }
    func collectionView(_ collectionView: UICollectionView, willPerformPreviewActionForMenuWith configuration: UIContextMenuConfiguration, animator: UIContextMenuInteractionCommitAnimating) {
        guard let item = configuration.identifier as? ContextItem, current(item) else { return }
        animator.addCompletion { [weak self] in
            guard let self, self.current(item) else { return }
            if item.entry.folder { self.model.openFolder(item.entry) } else { self.model.navigate(item.entry) }
        }
    }

    // MARK: Swipe actions (list)

    private func swipeActions(_ indexPath: IndexPath, leading: Bool) -> UISwipeActionsConfiguration? {
        guard let entry = entry(at: indexPath), !model.selecting else { return nil }
        let model = model
        let item = ContextItem(entry, scope: .current(model), folder: state.context)
        guard current(item) else { return nil }
        func action(_ title: String, _ work: @escaping @MainActor () -> Void) -> UIContextualAction {
            UIContextualAction(style: .normal, title: title) { [weak self] _, _, done in
                guard let self, self.current(item) else { done(false); return }
                work(); done(true)
            }
        }
        var actions: [UIContextualAction] = []
        if entry.inTrash {
            if leading {
                let restore = action("Restore") { model.restore([entry]) }
                restore.image = UIImage(systemName: "arrow.uturn.backward"); restore.backgroundColor = .systemGreen
                actions = [restore]
            } else {
                let purge = action("Delete") { model.confirmation = .deletePermanently([entry]) }
                purge.image = UIImage(systemName: "trash.slash"); purge.backgroundColor = .systemRed
                actions = [purge]
            }
        } else if leading {
            let share = action("Share") { model.share([entry]) }
            share.image = UIImage(systemName: "square.and.arrow.up"); share.backgroundColor = .systemBlue
            let info = action("Info") { model.sheet = .info([entry]) }
            info.image = UIImage(systemName: "info.circle"); info.backgroundColor = .systemGray
            actions = [share, info]
        } else if !entry.anchor {
            // Tinted rather than destructive: the row stays until the listing refreshes.
            let delete = action("Delete") { model.delete([entry]) }
            delete.image = UIImage(systemName: "trash"); delete.backgroundColor = .systemRed
            let rename = action("Rename") { model.prompt = .rename(entry) }
            rename.image = UIImage(systemName: "pencil"); rename.backgroundColor = .systemIndigo
            actions = [delete, rename]
        }
        guard !actions.isEmpty else { return nil }
        let configuration = UISwipeActionsConfiguration(actions: actions)
        configuration.performsFirstActionWithFullSwipe = leading
        return configuration
    }

    // MARK: Keyboard

    private var focusedEntry: ExplorerEntry? {
        guard let cell = UIFocusSystem.focusSystem(for: collectionView)?.focusedItem as? UICollectionViewCell,
              let indexPath = collectionView.indexPath(for: cell) else { return nil }
        return entry(at: indexPath)
    }
    var hasTargets: Bool { currentRows && (!model.selection.isEmpty || focusedEntry != nil) }
    private var keyboardTargets: [ExplorerEntry] {
        if !model.selection.isEmpty { return model.selectedEntries }
        return focusedEntry.map { [$0] } ?? []
    }
    func copyTargets(cut: Bool) { model.copyToClipboard(keyboardTargets, cut: cut) }
    func deleteTargets() { model.delete(keyboardTargets) }
    /// Space previews (folders show Get Info); letters jump to the first matching name.
    func handle(_ key: UIKey) -> Bool {
        guard currentRows, key.modifierFlags.intersection([.command, .control, .alternate]).isEmpty else { return false }
        if key.keyCode == .keyboardSpacebar, let entry = focusedEntry {
            if entry.folder { model.sheet = .info([entry]) } else { model.navigate(entry) }
            return true
        }
        let characters = key.charactersIgnoringModifiers
        guard characters.count == 1, let scalar = characters.unicodeScalars.first, CharacterSet.alphanumerics.contains(scalar) else { return false }
        let now = Date()
        typed = now.timeIntervalSince(typedAt) > 1 ? characters.lowercased() : typed + characters.lowercased()
        typedAt = now
        let prefix = typed
        if let match = state.listing.items.first(where: { $0.name.lowercased().hasPrefix(prefix) }) { model.highlighted = match.id }
        return true
    }

    // MARK: Holding to pick folders

    /// Whether a finger at `point` may hold: empty space (no item, header or footer) at the public top level.
    fileprivate func mayHold(at point: CGPoint) -> Bool {
        guard currentRows, state.holdPicks, !model.selecting, swipe?.active != true, collectionView.indexPathForItem(at: point) == nil else { return false }
        let kinds = [UICollectionView.elementKindSectionHeader, Self.rootFooterKind]
        return !kinds.contains { kind in
            collectionView.visibleSupplementaryViews(ofKind: kind).contains { $0.frame.contains(point) }
        }
    }
    fileprivate func beginHold() {
        guard state.holdPicks, !holding else { return }
        holding = true
        // The held finger does not scroll the list.
        collectionView.panGestureRecognizer.isEnabled = false
    }
    fileprivate func endHold(clearingPicks: Bool = true) {
        guard holding else { return }
        holding = false
        collectionView.panGestureRecognizer.isEnabled = true
        if clearingPicks { model.endHold() }
    }
    /// Another finger tapped while holding: a folder there is picked.
    fileprivate func holdTap(at point: CGPoint) {
        guard holding, let indexPath = collectionView.indexPathForItem(at: point), let entry = entry(at: indexPath) else { return }
        model.pickHeld(entry)
    }

    // MARK: Pinch

    @objc private func pinched(_ gesture: UIPinchGestureRecognizer) {
        // A picture opened by this spread follows the fingers until they lift.
        if let spreading {
            switch gesture.state {
            case .changed:
                // Fingers back together (closer than where they began): letting go closes it,
                // and the picture says so (with a tap felt as it starts and stops saying it).
                let closing = gesture.scale < 1
                if closing != spreadClosing { spreadClosing = closing; UIImpactFeedbackGenerator(style: closing ? .medium : .light).impactOccurred() }
                if let frame = spreadFrame(gesture, tile: spreading.tile, id: spreading.id) {
                    model.stage.spread(spreading.id, frame: frame.points, place: frame.place, closing: closing)
                }
            case .ended, .cancelled, .failed:
                self.spreading = nil; spreadClosing = false
                model.stage.endSpread(spreading.id, close: gesture.state == .ended && gesture.scale < 1)
            default: break
            }
            return
        }
        // Two fingers spread on one media file open it as a picture that plays it over and over;
        // pinched in on it, nothing happens (the tiles keep their size).
        if let spread = spreadEntry {
            if gesture.state == .changed, gesture.scale > 1.18, !painting {
                spreadEntry = nil; pinchBase = nil; spreadHold = true
                let id = UUID()
                // The tile's size, as wide as it shows its media (a list row by its height).
                let tile = CGSize(width: min(spread.tile.width, spread.tile.height * 16 / 9), height: spread.tile.height)
                spreading = (id, tile)
                // The list stops scrolling under the fingers.
                collectionView.panGestureRecognizer.isEnabled = false; collectionView.panGestureRecognizer.isEnabled = true
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                if let frame = spreadFrame(gesture, tile: tile, id: id) { model.stage.spread(id, frame: frame.points, place: frame.place) }
                model.openLoopingPicture(spread.entry, id: id)
            } else if [.ended, .cancelled, .failed].contains(gesture.state) { spreadEntry = nil }
            return
        }
        guard state.layout == .grid, !selectionRefused, !holding else { return }
        switch gesture.state {
        case .began: pinchBase = model.tileSize
        case .changed:
            // Steps of 20 points: the layout changes at most a dozen times per pinch.
            guard let base = pinchBase else { return }
            let next = ViewOptionsMenu.clamp(base * Double(gesture.scale))
            if next != model.tileSize { model.tileSize = next }
        default: pinchBase = nil
        }
    }

    /// Where a spread's picture shows: centered between the fingers, its tile's width times their
    /// spread, in its media's shape, on the stage (measured in the stage when it is up, else in the
    /// window, whose safe area it keeps to).
    private func spreadFrame(_ gesture: UIPinchGestureRecognizer, tile: CGSize, id: UUID) -> (points: CGRect, place: StageRect)? {
        LibraryMediaSpread.frame(gesture, tileWidth: tile.width, id: id, model: model)
    }
}

/// Lets a gesture run together with every other one while `allowed` says so (two fingers on one
/// media file: the spread must not wait for the list's scrolling or selecting).
private final class SimultaneousGestures: NSObject, UIGestureRecognizerDelegate {
    var allowed: @MainActor () -> Bool = { false }
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        MainActor.assumeIsolated { allowed() }
    }
}

/// Sees two fingers land on the explorer and tells the coordinator where, without ever recognizing:
/// every other gesture runs as before.
private final class FingerWatcher: UIGestureRecognizer, UIGestureRecognizerDelegate {
    private weak var coordinator: ExplorerCoordinator?
    private var touches: [UITouch] = []
    /// Where the first two fingers went down.
    private var starts: [CGPoint] = []
    init(coordinator: ExplorerCoordinator) {
        self.coordinator = coordinator
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false; delaysTouchesBegan = false; delaysTouchesEnded = false
        delegate = self
    }
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        self.touches.append(contentsOf: touches)
        guard let view, self.touches.count == 2 else { return }
        starts = self.touches.map { $0.location(in: view) }
        coordinator?.noteFingers(starts)
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { super.touchesEnded(touches, with: event); lift(touches) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { super.touchesCancelled(touches, with: event); lift(touches) }
    private func lift(_ ended: Set<UITouch>) {
        touches.removeAll { ended.contains($0) }
        if touches.isEmpty { state = .failed; coordinator?.fingersLifted() }
    }
    override func reset() { super.reset(); touches = []; starts = [] }

    /// The first two fingers since they went down: how much farther apart they are, and how far
    /// their midpoint moved.
    func motion() -> (spread: CGFloat, travel: CGFloat)? {
        guard let view, touches.count >= 2, starts.count == 2 else { return nil }
        let a = touches[0].location(in: view), b = touches[1].location(in: view)
        let spread = hypot(a.x - b.x, a.y - b.y) - hypot(starts[0].x - starts[1].x, starts[0].y - starts[1].y)
        let travel = hypot((a.x + b.x - starts[0].x - starts[1].x) / 2, (a.y + b.y - starts[0].y - starts[1].y) / 2)
        return (spread, travel)
    }
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool { true }
}

/// One finger held still on empty space at the public top level turns taps of other fingers into picks
/// (`AppModel.pickHeld`): the folders tapped are selected in order instead of opened. Never recognizes,
/// so every other gesture runs as before; lifting the held finger returns to ordinary taps.
private final class HoldWatcher: UIGestureRecognizer, UIGestureRecognizerDelegate {
    private weak var coordinator: ExplorerCoordinator?
    private var held: UITouch?
    private var heldStart = CGPoint.zero
    /// Every finger down on the list.
    private var down = Set<ObjectIdentifier>()
    private var holding = false
    private var pending: Task<Void, Never>?
    /// Taps of other fingers in progress: where and when each went down.
    private var taps: [ObjectIdentifier: (start: CGPoint, time: TimeInterval)] = [:]
    private static let delay: TimeInterval = 0.3
    private static let slop: CGFloat = 12

    init(coordinator: ExplorerCoordinator) {
        self.coordinator = coordinator
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false; delaysTouchesBegan = false; delaysTouchesEnded = false
        delegate = self
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        guard let view else { return }
        for touch in touches {
            down.insert(ObjectIdentifier(touch))
            let point = touch.location(in: view)
            if held == nil, !holding {
                guard coordinator?.mayHold(at: point) == true else { continue }
                held = touch; heldStart = point
                pending = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(Self.delay))
                    guard let self, !Task.isCancelled, self.held != nil else { return }
                    self.holding = true
                    self.coordinator?.beginHold()
                }
            } else if holding {
                taps[ObjectIdentifier(touch)] = (point, touch.timestamp)
            }
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        guard let view else { return }
        for touch in touches {
            let point = touch.location(in: view)
            if touch === held, !holding, hypot(point.x - heldStart.x, point.y - heldStart.y) > Self.slop {
                // It moved before it was held: a scroll, not a hold.
                pending?.cancel(); pending = nil; held = nil
            } else if let tap = taps[ObjectIdentifier(touch)], hypot(point.x - tap.start.x, point.y - tap.start.y) > Self.slop {
                taps[ObjectIdentifier(touch)] = nil
            }
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        guard let view else { return }
        for touch in touches where touch !== held {
            if let tap = taps.removeValue(forKey: ObjectIdentifier(touch)), touch.timestamp - tap.time < 0.5 {
                coordinator?.holdTap(at: touch.location(in: view))
            }
        }
        lift(touches)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        for touch in touches { taps[ObjectIdentifier(touch)] = nil }
        lift(touches)
    }

    private func lift(_ ended: Set<UITouch>) {
        for touch in ended { down.remove(ObjectIdentifier(touch)) }
        if let held, ended.contains(held) { release() }
        if down.isEmpty { state = .failed }
    }

    private func release() {
        pending?.cancel(); pending = nil
        held = nil; taps = [:]
        if holding { holding = false; coordinator?.endHold() }
    }

    override func reset() {
        super.reset()
        down = []
        release()
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool { true }
}
