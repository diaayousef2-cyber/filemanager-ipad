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
    /// Nil: the app's accent.
    var tint: Color?
    var selection: Set<String> = []
    var highlighted: String?
    var cut: Set<String> = []
    var collapsed: Set<String> = []
    /// The size a slider is asking for right now; the stored one changes when it is let go.
    var sizing: Double?
    var showsSelectionBar = false
    /// The stage has finished covering this explorer; no backing view should draw or be traversed.
    var hidesCoveredBacking = false
    /// The color of the page and of rows, which UIKit draws.
    var background = AppBackground.standard
    /// The public top level: a finger held on empty space makes taps pick folders instead of opening them.
    var holdPicks = false
    var showsHiddenFiles = false
    /// Photos, GIFs and videos show as a gallery in their own sections (icons view, grouped by kind).
    var gallery = false
    /// Gallery videos are about twice as wide.
    var largeVideos = false
    /// Changes when another folder, collection or library is shown.
    var context = ""
    /// The open folders or albums from the outermost, by row identifier.
    var trail: [String] = []
    /// Levels of the path: more is deeper.
    var depth = 0

    /// What decides the sizes of rows, tiles and headers besides the layout itself.
    struct Geometry: Equatable { var tileSize: Double, locations: Bool, gallery: Bool, largeVideos: Bool, extensions: Bool }
    /// Names with their extensions are longer and may need a second line.
    var geometry: Geometry { Geometry(tileSize: style.tileSize, locations: style.showsLocations, gallery: gallery, largeVideos: largeVideos, extensions: style.showExtensions) }
}

/// The explorer's icons and list views: a `UICollectionView` over compositional layouts that asks the arranged
/// listing directly for every row, so nothing on the main actor grows with the number of items. Arranging and
/// comparing happen elsewhere (`AppModel.updateVisible`). Cells host SwiftUI content and receive plain values, so
/// they never observe the whole app model.
struct ExplorerCollectionView: UIViewRepresentable {
    let model: AppModel
    let header: HeaderTracker
    let state: ExplorerCollectionState
    @Environment(\.thumbnailPlaybackVisible) private var presentationVisible
    @Environment(\.stageHidesExplorerBacking) private var hidesCoveredBacking
    func makeCoordinator() -> ExplorerCoordinator { ExplorerCoordinator(model: model, header: header) }
    func makeUIView(context: Context) -> ExplorerContainer { context.coordinator.makeView() }
    func updateUIView(_ view: ExplorerContainer, context: Context) {
        var presentation = state
        presentation.style.presentationVisible = presentationVisible
        presentation.hidesCoveredBacking = hidesCoveredBacking
        context.coordinator.update(presentation)
    }
    static func dismantleUIView(_ view: ExplorerContainer, coordinator: ExplorerCoordinator) { coordinator.tearDown() }
}

/// Keyboard and Edit-menu handling: ⌘C, ⌘X, ⌘V and ⌘A reach the explorer through the responder
/// chain only when no text field is first responder. Space previews, letters jump to names.
final class ExplorerUICollectionView: UICollectionView {
    weak var coordinator: ExplorerCoordinator?
    /// If hiding the native backing takes its keyboard responder away, return it only when
    /// this same explorer is visible again and no new responder has taken its place.
    var heldKeyboardFocusForCover = false
    /// How far the list reaches below the screen while its tiles are drawn smaller. What lies behind them stays as it is.
    var reach: CGFloat = 0
    override func layoutSubviews() {
        super.layoutSubviews()
        if reach > 0, let back = backgroundView { back.frame.size.height = bounds.height - reach }
    }
    override var canBecomeFirstResponder: Bool { true }
    /// The explorer takes first responder only for Edit commands from a hardware keyboard; UIKit
    /// would otherwise raise the on-screen keyboard for it (seen with every menu that opened).
    private let noKeyboard = UIView(frame: .zero)
    override var inputView: UIView? { noKeyboard }
    override var inputAccessoryView: UIView? { nil }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        // After SwiftUI's update that shows it: the change of focus asks SwiftUI for what it is still working out.
        DispatchQueue.main.async { [weak self] in
            guard let self, window != nil else { return }
            coordinator?.watchBar()
            guard !isFirstResponder, !(UIResponder.currentFirst is UITextInput) else { return }
            becomeFirstResponder()
        }
    }
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        switch action {
        case #selector(copy(_:)), #selector(cut(_:)), #selector(delete(_:)): return coordinator?.hasTargets == true
        case #selector(paste(_:)): return coordinator?.model.takesPaste == true
        case #selector(selectAll(_:)): return coordinator?.model.visible.isEmpty == false
        default: return super.canPerformAction(action, withSender: sender)
        }
    }
    override func copy(_ sender: Any?) { coordinator?.copyTargets(cut: false) }
    override func cut(_ sender: Any?) { coordinator?.copyTargets(cut: true) }
    override func paste(_ sender: Any?) {
        guard let model = coordinator?.model, model.takesPaste else { return }
        // In-app items first; otherwise an image, link or text from another app becomes a file.
        if model.pasteReady { model.source.paste() } else if model.canImport { model.pasteFromClipboard() }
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

extension AppModel {
    /// Whether the open place takes a Paste command now. UIKit asks this again and again, long before anyone pastes:
    /// never look into the system clipboard here.
    var takesPaste: Bool {
        (canImport || pasteReady) && folderInFront && stage.fullItem == nil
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

/// A tile or row that gives under the finger. Its content moves, not the cell, whose place belongs to the layout.
final class ExplorerTileCell: UICollectionViewCell {
    var shown: ExplorerCellState?
    let press = PressState()
    /// UIKit dims a dragged cell here; `ExplorerCellState.lifted` shows its place instead.
    override func dragStateDidChange(_ dragState: UICollectionViewCell.DragState) {}
    override var isHighlighted: Bool {
        didSet {
            guard oldValue != isHighlighted, !Design.Motion.reduced else { return }
            press.pressed = isHighlighted
            Design.Motion.animate(.quick) { self.contentView.transform = self.isHighlighted ? CGAffineTransform(scaleX: 0.96, y: 0.96) : .identity }
        }
    }
}
final class ExplorerRowCell: UICollectionViewListCell {
    var shown: ExplorerCellState?
    override func dragStateDidChange(_ dragState: UICollectionViewCell.DragState) {}
}
/// Hosts the big title, a section's header or the places under the root listing.
final class ExplorerSupplement: UICollectionViewCell {
    /// The section it heads; nil for the big title and the footer.
    var section: Int?
}
