import SwiftUI
import UIKit
import FileManagerCore

/// Drives the explorer's collection view. This file: what it holds and how it is set up. Extensions, by topic:
/// layout, updates, selection, menus and keys, fingers (spread, pinch, hold), size of the tiles, prefetching, drag
/// and drop.
@MainActor final class ExplorerCoordinator: NSObject {
    let model: AppModel
    let header: HeaderTracker
    var state = ExplorerCollectionState()
    /// What the collection view was told. Its sections and rows are counted from here, so this changes only
    /// together with a reload or inside a batch update.
    struct Shown {
        var listing = ExplorerListing()
        var map = ListingMap()
        var context: String?
        var layout = ExplorerLayout.grid
        var collapsed: Set<String> = []
        /// The rows of `context` are in, not only its title.
        var arrived = false
    }
    var shown = Shown()
    /// SwiftUI is handing over a new state: nothing it reads may change meanwhile.
    var updating = false
    var geometry: ExplorerCollectionState.Geometry?
    weak var container: ExplorerContainer!
    var collectionView: ExplorerUICollectionView!
    var swipe: FolderSwipe?
    var place: PlaceMotion?
    /// Listings as they looked when they were left, newest last, for a swipe back to show. Snapshot views
    /// (no drawing on the CPU), a few at most, and never across a lock or a change of library.
    var pictures: [(context: String, view: UIView)] = []
    /// The picture of the folder a tap just opened (in the container), for its rows to grow out of.
    var opening: (folder: String, rect: CGRect)?
    /// Going up: the folder left behind, for its picture to shrink into.
    var leaving: String?
    var rising = false
    var scrolledHighlight: String?
    /// The row the keyboard goes to next.
    var focusTarget: IndexPath?

    // Section headers on screen, to know which one is held at the top.
    var supplements = NSHashTable<ExplorerSupplement>.weakObjects()
    /// Which names need two lines.
    let names = NameWidths()
    /// The width the sections were laid out for.
    var layoutWidth: CGFloat = 0
    /// Tiles that change size under the fingers or a slider (ExplorerCoordinator+Sizing.swift).
    var resizing: Resizing?
    /// Pictures the icons will need, read while the list rests.
    var warming: Task<Void, Never>?
    var warmTokens: [ThumbnailLoader.Token] = []

    // Prefetching. UIKit cancels by original coordinates, not by the item currently there.
    // Transfer visible leases to actual cell objects so changes cannot detach a neighbor.
    struct PrefetchLease {
        let entry: ExplorerEntry
        let bucket: Int
        let token: ThumbnailLoader.Token
    }
    var prefetchTokens: [IndexPath: PrefetchLease] = [:]
    var displayedPrefetch: [ObjectIdentifier: PrefetchLease] = [:]
    var lastScroll: (offset: CGFloat, time: CFTimeInterval)?

    /// Fingers pass over rows to choose them, or to let them go; nil otherwise.
    var sweep: SelectionSweep?
    var listPaint: ListPaint?
    var painting: Bool { sweep != nil || listPaint != nil }
    weak var listPaintGesture: ListPaintGesture?
    var dropActive = false
    /// The folder or album under dragged rows.
    var dropSpot: String?
    /// What the finger last meant to the row under it, which holds on a little.
    var aimed: (id: String, aim: DropAim)?
    /// The file it rests on, and a moment later the file it would share a new folder with.
    var resting: String?
    var joined: String?
    var restTimer: Task<Void, Never>?
    /// What was dropped is still on its way into the lit folder.
    var landing: Task<Void, Never>?
    /// Rows that were dropped elsewhere: their places stay empty until the list knows.
    var departing: Set<String> = []
    var departure: Task<Void, Never>?
    /// Rows of this list are being dragged, and the room made for them (ExplorerCoordinator+Arranging.swift).
    var lifting = false
    var gap: ReorderGap?
    /// Where the dragged rows stand, worked out once: there can be a hundred thousand, and the finger asks at every movement.
    var liftedRows: (revision: Int, collapsed: Set<String>, count: Int, section: Int, rows: [Int])?
    /// Dropped into the gap: it stays until the new order arrives.
    var gapSettling = false
    var gapTimeout: Task<Void, Never>?
    var typed = ""
    var typedAt = Date.distantPast
    var typing: Task<Void, Never>?

    // Two fingers: see ExplorerCoordinator+Fingers.swift.
    var claim = FingerClaim()
    /// The scale of the pinch when the tiles began to follow it; nil before.
    var pinchStart: CGFloat?
    /// One of its fingers lifted: nothing more happens until the other one has.
    var pinchDone = false
    weak var holdWatcher: HoldWatcher?
    var spreadEntry: (entry: ExplorerEntry, tile: CGSize)?
    var spreading: (id: UUID, tile: CGSize)?
    var spreadHold = false
    var selectionRefused = false
    var spreadClosing = false
    weak var watcher: FingerWatcher?
    let pinchDelegate = SimultaneousGestures()
    let besideDelegate = PlaceGestures()
    let barDelegate = BlankBarTaps()
    var barTaps: UITapGestureRecognizer?
    /// A finger is held on empty space at the public top level: taps pick folders.
    var holding = false
    /// A finger rests on empty space and may be about to hold: taps wait for that.
    var holdPending = false
    /// The last touch or click came with Command or Shift held: it chooses, and opens nothing.
    var choosing = false
    /// Shift was held with it: everything from the row chosen last to this one.
    var extending = false
    /// The row chosen last, where a run of rows begins.
    var lastChosen: String?
    /// Folders picked by complete taps since the hold began.
    var heldPicks: Set<String> = []

    static let titleKind = "explorer.title"
    private let tileCell: UICollectionView.CellRegistration<ExplorerTileCell, ExplorerCellState>
    private let rowCell: UICollectionView.CellRegistration<ExplorerRowCell, ExplorerCellState>

    init(model: AppModel, header: HeaderTracker? = nil) {
        self.model = model; self.header = header ?? HeaderTracker()
        tileCell = .init { [model] cell, _, state in Self.configure(cell, state, model) }
        rowCell = .init { [model] cell, _, state in Self.configure(cell, state, model) }
    }

    func makeView() -> ExplorerContainer {
        let container = ExplorerContainer(frame: .zero)
        container.backgroundColor = Design.uiCanvas
        let view = ExplorerUICollectionView(frame: .zero, collectionViewLayout: makeLayout())
        view.coordinator = self
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(view)
        // No shortcut bar either: the explorer has nothing to type.
        view.inputAssistantItem.leadingBarButtonGroups = []
        view.inputAssistantItem.trailingBarButtonGroups = []
        // Opaque (the explorer's canvas), so the enclosing folder stays hidden beneath it until a swipe moves it.
        view.backgroundColor = Design.uiCanvas
        view.backgroundView = UIHostingConfiguration { ExplorerBackdrop().environmentObject(self.model) }.margins(.all, 0).makeContentView()
        for kind in [UICollectionView.elementKindSectionHeader, Self.titleKind] {
            view.register(ExplorerSupplement.self, forSupplementaryViewOfKind: kind, withReuseIdentifier: kind)
        }
        view.alwaysBounceVertical = true
        // The page draws one fade of its own under the bar (`softTop`). The system's grew a hard band under a title held there.
        view.topEdgeEffect.isHidden = true
        view.keyboardDismissMode = .onDrag
        view.allowsMultipleSelection = true
        view.allowsSelectionDuringEditing = true
        view.allowsMultipleSelectionDuringEditing = true
        view.allowsFocus = true
        view.selectionFollowsFocus = false
        view.remembersLastFocusedIndexPath = true
        view.isSpringLoaded = true
        view.dragInteractionEnabled = true
        view.accessibilityIdentifier = "explorer.items"
        let refresh = UIRefreshControl()
        refresh.addAction(UIAction { [weak self, weak refresh] _ in
            // Only one finger pulls the list to read it again.
            guard let self, !self.claim.claimed, self.resizing == nil else { refresh?.endRefreshing(); return }
            Task { await self.model.refresh(); refresh?.endRefreshing() }
        }, for: .valueChanged)
        view.refreshControl = refresh
        collectionView = view; self.container = container
        view.dataSource = self
        view.delegate = self
        view.prefetchDataSource = self
        view.dragDelegate = self
        view.dropDelegate = self
        place = PlaceMotion(container: container, list: view)
        addFingers(to: view)
        addSwipe(to: container, list: view)
        return container
    }
    private func addSwipe(to container: ExplorerContainer, list: UIView) {
        let swipe = FolderSwipe(target: { [weak self] in
            self?.model.swipeBackTarget.map { FolderSwipe.Target(context: $0.context) }
        }, allowed: { [weak self] in
            guard let self else { return false }
            let free = !self.model.obscured && !self.model.unlockPrompt && self.state.style.presentationVisible && !self.model.selecting
                && !self.holding && !self.painting && self.spreading == nil && !self.spreadHold && self.resizing == nil && !self.claim.claimed
            // The finger takes over from a transition that is still running.
            if free { self.place?.finish() }
            return free
        }, picture: { [weak self] context, size in
            guard let self else { return nil }
            if self.state.showsHiddenFiles == self.model.showHiddenFiles, let still = self.pictures.last(where: { $0.context == context })?.view,
               abs(still.bounds.width - size.width) < 1, abs(still.bounds.height - size.height) < 1 { return still }
            // A resize, restored workspace, deep link or returning from a movie can
            // discard the GPU snapshot. Render real, bounded folder contents instead.
            guard let key = self.model.parentPageKey, key.context == context else { return nil }
            return UIHostingConfiguration {
                FolderBackUnderlay(model: self.model, pages: self.model.folderBackPages, key: key,
                                   style: self.state.style, layout: self.state.layout, top: self.collectionView.adjustedContentInset.top)
            }.margins(.all, 0).makeContentView()
        }, go: { [weak self] in self?.model.swipeBack() })
        swipe.attach(to: container, list: list)
        self.swipe = swipe
        container.resized = { [weak self] in
            guard let self else { return }
            self.swipe?.clear()
            // Column fits and the held row's screen position belong to the OLD geometry.
            // Rotation / Stage Manager must not settle that transient size into preferences.
            self.dropResizing(applyWaitingRows: true)
            // Tiles in view were made for the old width: their pictures are now lower or higher, and the names below them move along.
            self.collectionView.layoutIfNeeded()
            self.reconfigureVisible()
        }
    }
    func tearDown() {
        rememberSpot()
        listPaintGesture?.isEnabled = false; finishListPaint()
        pictures = []
        typing?.cancel(); warming?.cancel(); gapTimeout?.cancel(); restTimer?.cancel(); landing?.cancel(); departure?.cancel(); coolDown()
        place?.finish(); swipe?.clear()
        stopPrefetching()
    }

    // MARK: Rows

    /// SwiftUI may not yet have updated UIKit when a second tap is delivered.
    var currentRows: Bool { shown.arrived && shown.context == state.context && model.listingContext == state.context }
    func entry(at indexPath: IndexPath) -> ExplorerEntry? { currentRows ? shownEntry(indexPath) : nil }
    /// The row on screen, whether or not it may still be used.
    func shownEntry(_ indexPath: IndexPath) -> ExplorerEntry? {
        // UIKit can begin a selection extension over empty space with no item.
        guard indexPath.count == 2,
              let row = shown.map.position(.init(section: indexPath.section, item: indexPath.item)),
              shown.listing.items.indices.contains(row) else { return nil }
        return shown.listing.items[row]
    }
    func indexPath(for id: String) -> IndexPath? {
        shown.listing.index[id].flatMap { shown.map.spot(of: $0) }.map { IndexPath(item: $0.item, section: $0.section) }
    }
    func cellState(_ entry: ExplorerEntry) -> ExplorerCellState {
        var style = state.style
        style.gallery = state.gallery && shown.layout == .grid && (entry.kind == .image || entry.kind == .video)
        let section = shown.layout == .list ? nil : indexPath(for: entry.id)?.section
        let side = section.map { CGFloat(laidFit(section: $0, width: layoutWidth).side) } ?? CGFloat(style.tileSize)
        let look = TileLook(side: Double(shown.layout == .list ? TileSize.usual : side)), artwork = shown.listing.artwork[entry.id]
        style.pictureSide = shown.layout == .list ? 44 : pictureSide(entry, section: section, gallery: style.gallery)
        return ExplorerCellState(entry: entry, style: style, selected: state.selection.contains(entry.id),
                                 highlighted: state.highlighted == entry.id, cut: state.cut.contains(entry.id), artwork: artwork, tint: state.tint,
                                 targeted: dropSpot == entry.id, lifted: lifting && model.dragging.contains(entry.id) || departing.contains(entry.id), look: look, pictureHeight: shown.layout == .list ? nil : TileMetrics.pictureHeight(side: side),
                                 columns: shown.layout == .list && columns)
    }
    /// Wide enough for date, size and kind beside the name, at ordinary text sizes.
    private var columns: Bool { collectionView.bounds.width >= 820 && !collectionView.traitCollection.preferredContentSizeCategory.isAccessibilityCategory }

    static func configure(_ cell: ExplorerTileCell, _ state: ExplorerCellState, _ model: AppModel) {
        cell.shown = state
        cell.contentConfiguration = UIHostingConfiguration { ExplorerGridCell(state: state, model: model).environment(cell.press) }.margins(.all, 0)
        cell.backgroundConfiguration = .clear()
        // The keyboard's ring follows the tile.
        cell.focusEffect = UIFocusHaloEffect(roundedRect: cell.bounds, cornerRadius: state.radius, curve: .continuous)
        cell.accessibilityIdentifier = "item." + state.entry.name
    }
    static func configure(_ cell: ExplorerRowCell, _ state: ExplorerCellState, _ model: AppModel) {
        cell.shown = state
        cell.contentConfiguration = UIHostingConfiguration { ExplorerListRow(state: state, model: model) }
            .margins(.horizontal, Design.Space.l).margins(.vertical, 6)
        var background = UIBackgroundConfiguration.listCell()
        let marked = state.selected || state.highlighted || state.targeted
        background.backgroundColor = marked ? UIColor((state.tint ?? Design.accent).opacity(state.targeted ? 0.24 : 0.14)) : Design.uiPanel
        cell.backgroundConfiguration = background
        cell.accessibilityIdentifier = "item." + state.entry.name
    }
    /// Draws the visible rows whose state changed again, in place.
    func reconfigureVisible() {
        for indexPath in collectionView.indexPathsForVisibleItems {
            guard let entry = shownEntry(indexPath) else { continue }
            let next = cellState(entry)
            switch collectionView.cellForItem(at: indexPath) {
            case let cell as ExplorerTileCell: if cell.shown != next { Self.configure(cell, next, model) }
            case let cell as ExplorerRowCell: if cell.shown != next { Self.configure(cell, next, model) }
            default: break
            }
        }
    }
}

extension ExplorerCoordinator: UICollectionViewDataSource {
    func numberOfSections(in collectionView: UICollectionView) -> Int { shown.map.sections.count }
    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        shown.map.sections.indices.contains(section) ? shown.map.sections[section].rows.count : 0
    }
    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let state = shownEntry(indexPath).map(cellState) ?? ExplorerCellState(entry: ExplorerEntry(id: "", name: "", kind: .document, size: 0, modified: .distantPast),
                                                                              style: self.state.style, selected: false, highlighted: false, cut: false)
        if shown.layout == .list { return collectionView.dequeueConfiguredReusableCell(using: rowCell, for: indexPath, item: state) }
        return collectionView.dequeueConfiguredReusableCell(using: tileCell, for: indexPath, item: state)
    }
    func collectionView(_ collectionView: UICollectionView, viewForSupplementaryElementOfKind kind: String, at indexPath: IndexPath) -> UICollectionReusableView {
        let view = collectionView.dequeueReusableSupplementaryView(ofKind: kind, withReuseIdentifier: kind, for: indexPath)
        guard let view = view as? ExplorerSupplement else { return view }
        switch kind {
        case Self.titleKind:
            view.section = nil
            view.contentConfiguration = UIHostingConfiguration { ExplorerHeader().environmentObject(self.model) }.margins(.all, 0)
        default:
            view.section = indexPath.section
            configureHeader(view)
        }
        supplements.add(view)
        return view
    }
    /// Titles keep their proportion to the tiles: about the usual size up to 100 points, 1.6 times that at 320.
    static func headerScale(_ tileSize: Double) -> CGFloat { min(1.6, max(0.95, 0.95 + CGFloat(tileSize - 100) / 220 * 0.65)) }
    func title(of info: ExplorerSection) -> String { info.kind.flatMap { model.source.sectionTitle($0) } ?? info.title ?? "" }
    /// Counted when it is asked for: the section may have grown since its title was drawn.
    private func selectSection(_ id: String) {
        guard currentRows, let info = shown.map.sections.first(where: { $0.id == id })?.info else { return }
        Design.Motion.run { model.selecting = true }
        model.select(info.range, of: shown.listing.revision)
    }
    func configureHeader(_ view: ExplorerSupplement) {
        guard let index = view.section, shown.map.sections.indices.contains(index), let info = shown.map.sections[index].info else { view.contentConfiguration = nil; return }
        let folded = shown.map.sections[index].folded, list = shown.layout == .list, model = model
        let title = title(of: info)
        view.contentConfiguration = UIHostingConfiguration {
            ExplorerSectionHeader(title: title, symbol: info.symbol, tint: Design.Topic.calm.color, count: info.count, collapsed: folded, list: list, scale: list ? 1 : Self.headerScale(headerSize), inset: sideInset(of: index), select: { [weak self] in self?.selectSection(info.id) }) { model.toggleSection(info.id) }
                .modifier(LeavesSelection()).environmentObject(model)
        }.margins(.horizontal, list ? Design.Space.xs : 0).margins(.vertical, 0)
    }
}
