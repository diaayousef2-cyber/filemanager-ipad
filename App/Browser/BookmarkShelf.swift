import SwiftUI
import UIKit
import UniformTypeIdentifiers
import FileManagerCore

/// One native interaction owns both lift and drop. List's insert interaction used to steal
/// folder drops and its reusable rows lost SwiftUI's per-row drag session on navigation.
@MainActor struct BookmarkShelf: UIViewRepresentable {
    var model: BrowserModel
    var folder: UUID?
    var query: String
    var open: (BrowserBookmark) -> Void
    var edit: (BrowserBookmark) -> Void
    var remove: (BrowserBookmark) -> Void
    var close: () -> Void
    @Environment(\.dismiss) private var dismiss

    init(model: BrowserModel, folder: UUID?, query: String, open: @escaping (BrowserBookmark) -> Void, edit: @escaping (BrowserBookmark) -> Void,
         remove: @escaping (BrowserBookmark) -> Void, close: @escaping () -> Void) {
        self.model = model; self.folder = folder; self.query = query
        self.open = open; self.edit = edit; self.remove = remove; self.close = close
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITableView {
        let table = UITableView(frame: .zero, style: .insetGrouped)
        table.dragInteractionEnabled = true
        table.keyboardDismissMode = .onDrag
        table.accessibilityIdentifier = "bookmarks.shelf"
        // The page's light shows through; what an empty list says is drawn over it.
        table.backgroundColor = .clear
        table.rowHeight = UITableView.automaticDimension
        table.estimatedRowHeight = 56
        context.coordinator.install(table)
        return table
    }

    func updateUIView(_ table: UITableView, context: Context) { context.coordinator.update(self, in: table) }

    enum Row: Hashable { case up, entry(UUID) }
    struct Version: Equatable { var owner: UUID; var revision: UInt64; var folder: UUID?; var query: String }
    enum Target: Equatable { case inside(UUID?), gap(Int) }

    /// Central band enters a folder; its two edges remain usable for sibling ordering.
    /// Search order is not sibling order, so search only accepts explicit folder targets.
    static func target(row: BrowserBookmark, index: Int, fraction: CGFloat, searching: Bool) -> Target? {
        if row.isFolder, searching || (0.22...0.78).contains(fraction) { return .inside(row.id) }
        return searching ? nil : .gap(index + (fraction < 0.5 ? 0 : 1))
    }

    @MainActor final class Coordinator: NSObject, UITableViewDelegate, UITableViewDragDelegate, UITableViewDropDelegate {
        private var parent: BookmarkShelf
        private var version: Version?
        private var source: UITableViewDiffableDataSource<Int, Row>?
        private var items: [UUID: BrowserBookmark] = [:]
        private var rows: [BrowserBookmark] = []
        private var folderCounts: [UUID: Int] = [:]
        // Retain the native source gap even if a cell scrolls out and is reused mid-drag.
        private var lifted: Set<UUID> = []
        private var marked: Row?
        private struct DropKey: Equatable { var owner: UUID; var revision: UInt64; var moving: Set<UUID> }
        private var eligibility: (key: DropKey, folders: Set<UUID>?)?
        init(_ parent: BookmarkShelf) { self.parent = parent }

        func install(_ table: UITableView) {
            table.register(LiftCell.self, forCellReuseIdentifier: "bookmark")
            table.delegate = self; table.dragDelegate = self; table.dropDelegate = self
            source = UITableViewDiffableDataSource<Int, Row>(tableView: table) { [weak self] table, index, row in
                let cell = table.dequeueReusableCell(withIdentifier: "bookmark", for: index)
                self?.configure(cell, row: row)
                return cell
            }
        }

        func update(_ parent: BookmarkShelf, in table: UITableView) {
            self.parent = parent
            let next = Version(owner: parent.model.common.token, revision: parent.model.bookmarkRevision, folder: parent.folder, query: parent.query)
            guard next != version else { return }
            let animate = version != nil && table.window != nil && !UIAccessibility.isReduceMotionEnabled
            let oldVersion = version
            version = next
            rows = parent.query.isEmpty ? parent.model.bookmarks.listed(in: parent.folder) : parent.model.bookmarks.search(parent.query)
            // Reuse the projected rows. SwiftUI updates for WebKit progress or the keyboard
            // must not search/sort the entire library again just to decide if it is empty.
            if rows.isEmpty {
                let query = parent.query, atRoot = parent.folder == nil
                let view = UIHostingConfiguration {
                    Group {
                        if !query.isEmpty { NoResults(query: query) }
                        else if atRoot { EmptyState("No Bookmarks Yet", symbol: "book", message: "Save pages you want to find again.", tint: Design.Topic.documents.color) }
                        else { EmptyState("This Folder Is Empty", symbol: "folder", message: "Drag bookmarks onto it, or choose it while saving one.", tint: Design.Topic.documents.color) }
                    }
                }.makeContentView()
                view.backgroundColor = .clear; view.isUserInteractionEnabled = false
                table.backgroundView = view
            } else if table.backgroundView != nil { table.backgroundView = nil }
            let oldItems = items, oldCounts = folderCounts
            items = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
            folderCounts = Dictionary(uniqueKeysWithValues: rows.filter(\.isFolder).map { ($0.id, parent.model.bookmarkChildCount($0.id)) })
            var snapshot = NSDiffableDataSourceSnapshot<Int, Row>()
            snapshot.appendSections([0, 1])
            if parent.folder != nil { snapshot.appendItems([.up], toSection: 0) }
            if oldVersion?.folder != nil, parent.folder != nil { snapshot.reconfigureItems([.up]) }
            snapshot.appendItems(rows.map { .entry($0.id) }, toSection: 1)
            snapshot.reconfigureItems(rows.compactMap { record in
                guard oldItems[record.id] != nil,
                      oldItems[record.id] != record || oldCounts[record.id] != folderCounts[record.id] else { return nil }
                return .entry(record.id)
            })
            source?.apply(snapshot, animatingDifferences: animate)
        }

        private func configure(_ cell: UITableViewCell, row: Row) {
            cell.accessoryType = .none; cell.accessoryView = nil
            cell.accessibilityIdentifier = row == .up ? "bookmarks.up" : "bookmarks.item"
            cell.accessibilityTraits = .button
            var content = cell.defaultContentConfiguration()
            switch row {
            case .up:
                content.image = UIImage(systemName: "arrow.up.backward")
                let name = parent.folder.flatMap { parent.model.bookmarks.item($0)?.parent }.flatMap { parent.model.bookmarks.item($0)?.title } ?? "Bookmarks"
                content.text = "Up to \(name)"
            case .entry(let id):
                guard let item = items[id] else { return }
                content.text = item.title; content.textProperties.numberOfLines = 1
                (cell as? LiftCell)?.setActions(menu(for: id), name: item.title, folder: item.isFolder)
                if item.isFolder {
                    content.image = UIImage(systemName: "folder.fill")
                    content.imageProperties.tintColor = Design.Palette.orange.uiColor
                    content.secondaryText = Format.count(folderCounts[id, default: 0], "item")
                    cell.accessibilityIdentifier = "bookmarks.folder"
                } else {
                    content.image = (parent.model.icons.icon(for: item.address ?? "") ?? UIImage(systemName: "globe"))
                    content.imageProperties.maximumSize = CGSize(width: 26, height: 26)
                    content.imageProperties.cornerRadius = Design.Radius.small
                    content.secondaryText = item.address.flatMap { URL(string: $0)?.host } ?? item.address
                }
                content.secondaryTextProperties.numberOfLines = 1
                content.secondaryTextProperties.color = .secondaryLabel
            }
            content.imageProperties.reservedLayoutSize = CGSize(width: 28, height: 28)
            cell.contentConfiguration = content
            cell.accessibilityLabel = content.text
            cell.accessibilityValue = content.secondaryText
            if let cell = cell as? LiftCell {
                cell.lifted = { if case .entry(let id) = row { lifted.contains(id) } else { false } }()
                cell.marked = row == marked
            }
        }

        private func record(at index: IndexPath) -> BrowserBookmark? {
            guard case .entry(let id) = source?.itemIdentifier(for: index) else { return nil }
            return items[id]
        }

        func tableView(_ table: UITableView, didSelectRowAt indexPath: IndexPath) {
            table.deselectRow(at: indexPath, animated: true)
            if source?.itemIdentifier(for: indexPath) == .up { parent.dismiss() }
            else if let row = record(at: indexPath) { parent.open(row) }
        }

        func tableView(_ table: UITableView, trailingSwipeActionsConfigurationForRowAt path: IndexPath) -> UISwipeActionsConfiguration? {
            guard let row = record(at: path) else { return nil }
            let remove = UIContextualAction(style: .destructive, title: "Delete") { [weak self] _, _, done in
                done(true); self?.parent.remove(row)
            }
            remove.image = UIImage(systemName: "trash")
            let edit = UIContextualAction(style: .normal, title: "Edit") { [weak self] _, _, done in
                done(true); self?.parent.edit(row)
            }
            edit.image = UIImage(systemName: "pencil")
            let actions = UISwipeActionsConfiguration(actions: [remove, edit]); actions.performsFirstActionWithFullSwipe = false
            return actions
        }

        // Holding a row belongs exclusively to UITableView's native drag interaction. A
        // row-wide context menu interprets the exact same hold as a menu and can trigger
        // Edit when the finger reaches a folder. Keep these actions on their own button.
        private func menu(for id: UUID) -> UIMenu {
            UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] complete in
                complete(self?.actions(for: id) ?? [])
            }])
        }

        private func actions(for id: UUID) -> [UIAction] {
            guard let row = items[id], parent.model.browsingAvailable else { return [] }
            var actions: [UIAction] = [
                UIAction(title: "Edit or Move…", image: UIImage(systemName: "pencil")) { [weak self] _ in self?.parent.edit(row) }
            ]
            if let url = row.address.flatMap(URL.init(string:)) {
                actions += [
                    UIAction(title: "Open in This Tab", image: UIImage(systemName: "arrow.up.right.square")) { [weak self] _ in if let self, parent.model.loadPage(url, byHand: true) { parent.close() } },
                    UIAction(title: "Open in Background", image: UIImage(systemName: "square.on.square.dashed")) { [weak self] _ in self?.parent.model.openInNewTab(url, background: true) },
                    UIAction(title: "Add to Reading List", image: UIImage(systemName: "eyeglasses")) { [weak self] _ in self?.parent.model.addToReadingList(url, title: row.title) },
                    UIAction(title: "Copy Link", image: UIImage(systemName: "link")) { _ in UIPasteboard.general.url = url }
                ]
            } else {
                let hasLinks = parent.model.bookmarks.items.contains { $0.parent == row.id && $0.address != nil }
                actions.append(UIAction(title: "Open Bookmarks in New Tabs", image: UIImage(systemName: "plus.square.on.square"), attributes: hasLinks ? [] : [.disabled]) { [weak self] _ in
                    self?.parent.model.openBookmarks(in: row.id)
                })
            }
            if parent.query.isEmpty, let index = rows.firstIndex(where: { $0.id == row.id }) {
                for (offset, title, symbol) in [(-1, "Move Up", "arrow.up"), (1, "Move Down", "arrow.down")] where rows.indices.contains(index + offset) {
                    actions.append(UIAction(title: title, image: UIImage(systemName: symbol)) { [weak self] _ in
                        guard let self, parent.query.isEmpty, let current = rows.firstIndex(where: { $0.id == row.id }), rows.indices.contains(current + offset) else { return }
                        let token = BookmarkDrag(owner: parent.model.common.token, id: row.id)
                        parent.model.dropBookmarks([token], in: parent.folder, atListed: current + (offset > 0 ? 2 : -1))
                    })
                }
            }
            actions.append(UIAction(title: "Delete", image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in self?.parent.remove(row) })
            return actions
        }

        // Local object delivery is synchronous, no bytes on disk, no providers to race or reorder.
        private func drag(at path: IndexPath, table: UITableView) -> [UIDragItem] {
            guard let row = record(at: path) else { return [] }
            let provider = NSItemProvider()
            provider.registerDataRepresentation(forTypeIdentifier: UTType.browserBookmark.identifier, visibility: .ownProcess) { completion in
                completion(Data(row.id.uuidString.utf8), nil); return nil
            }
            let item = UIDragItem(itemProvider: provider)
            item.localObject = BookmarkDrag(owner: parent.model.common.token, id: row.id)
            // Capture the presentation configuration before the lift hides the source. The
            // system asks lazily for the preview; never snapshot the now-invisible source.
            if let cell = table.cellForRow(at: path), let config = cell.contentConfiguration as? UIListContentConfiguration {
                let size = cell.contentView.bounds.size
                item.previewProvider = {
                    let preview = UIListContentView(configuration: config)
                    preview.frame = CGRect(origin: .zero, size: size)
                    preview.backgroundColor = Design.uiPanel
                    let params = UIDragPreviewParameters()
                    params.visiblePath = UIBezierPath(roundedRect: preview.bounds, cornerRadius: Design.Radius.control)
                    return UIDragPreview(view: preview, parameters: params)
                }
            }
            return [item]
        }

        func tableView(_ table: UITableView, itemsForBeginning session: any UIDragSession, at path: IndexPath) -> [UIDragItem] { drag(at: path, table: table) }
        func tableView(_ table: UITableView, dragSessionIsRestrictedToDraggingApplication session: any UIDragSession) -> Bool { true }

        func tableView(_ table: UITableView, dragSessionWillBegin session: any UIDragSession) {
            lifted = Set(session.items.compactMap { ($0.localObject as? BookmarkDrag)?.id })
            for cell in table.visibleCells {
                if let path = table.indexPath(for: cell), let item = record(at: path) { (cell as? LiftCell)?.lifted = lifted.contains(item.id) }
            }
        }

        func tableView(_ table: UITableView, dragSessionDidEnd session: any UIDragSession) {
            lifted.removeAll(); setMarked(nil, in: table)
            for cell in table.visibleCells { (cell as? LiftCell)?.lifted = false }
        }

        func tableView(_ table: UITableView, canHandle session: any UIDropSession) -> Bool {
            session.localDragSession != nil && !session.items.isEmpty && session.items.allSatisfy {
                ($0.localObject as? BookmarkDrag)?.owner == parent.model.common.token
            }
        }

        private func target(_ point: CGPoint, table: UITableView) -> Target? {
            guard let path = table.indexPathForRow(at: point) else {
                return parent.query.isEmpty ? .gap(point.y < table.rect(forSection: 1).minY ? 0 : rows.count) : nil
            }
            if path.section == 0 {
                guard let folder = parent.folder else { return nil }
                return .inside(parent.model.bookmarks.item(folder)?.parent)
            }
            guard let record = record(at: path) else { return nil }
            let rect = table.rectForRow(at: path)
            return BookmarkShelf.target(row: record, index: path.row, fraction: (point.y - rect.minY) / max(1, rect.height), searching: !parent.query.isEmpty)
        }

        private func setMarked(_ row: Row?, in table: UITableView) {
            guard marked != row else { return }
            let prior = marked; marked = row
            for key in [prior, row].compactMap({ $0 }) {
                if let index = source?.indexPath(for: key), let cell = table.cellForRow(at: index) as? LiftCell { cell.marked = key == row }
            }
        }

        private func permits(_ target: Target, moving: [UIDragItem]) -> Bool {
            let key = DropKey(owner: parent.model.common.token, revision: parent.model.bookmarkRevision,
                              moving: Set(moving.compactMap { ($0.localObject as? BookmarkDrag)?.id }))
            if eligibility?.key != key { eligibility = (key, parent.model.bookmarks.dropFolders(for: key.moving)) }
            guard let folders = eligibility?.folders else { return false }
            let folder: UUID?
            switch target { case .inside(let id): folder = id; case .gap: folder = parent.folder }
            return folder.map(folders.contains) ?? true
        }

        func tableView(_ table: UITableView, dropSessionDidUpdate session: any UIDropSession, withDestinationIndexPath destination: IndexPath?) -> UITableViewDropProposal {
            let point = session.location(in: table)
            guard let target = target(point, table: table), self.tableView(table, canHandle: session), permits(target, moving: session.items) else {
                setMarked(nil, in: table); return UITableViewDropProposal(operation: .forbidden)
            }
            if case .inside = target {
                let path = table.indexPathForRow(at: point)
                setMarked(path.flatMap { source?.itemIdentifier(for: $0) }, in: table)
                return UITableViewDropProposal(operation: .move, intent: .insertIntoDestinationIndexPath)
            }
            setMarked(nil, in: table)
            return UITableViewDropProposal(operation: .move, intent: .insertAtDestinationIndexPath)
        }

        func tableView(_ table: UITableView, dropSessionDidExit session: any UIDropSession) { setMarked(nil, in: table) }
        func tableView(_ table: UITableView, dropSessionDidEnd session: any UIDropSession) { eligibility = nil; setMarked(nil, in: table) }

        func tableView(_ table: UITableView, performDropWith coordinator: any UITableViewDropCoordinator) {
            defer { setMarked(nil, in: table) }
            let point = coordinator.session.location(in: table)
            guard let target = target(point, table: table), self.tableView(table, canHandle: coordinator.session) else { return }
            let drags = coordinator.items.compactMap { $0.dragItem.localObject as? BookmarkDrag }
            let accepted: Bool
            switch target {
            case .inside(let folder): accepted = parent.model.dropBookmarks(drags, in: folder, atListed: nil)
            case .gap(let index): accepted = parent.model.dropBookmarks(drags, in: parent.folder, atListed: index)
            }
            guard accepted else { return }
            let destination = table.indexPathForRow(at: point).flatMap { source?.itemIdentifier(for: $0) }
            update(parent, in: table)
            for item in coordinator.items {
                if case .inside = target, let destination, let index = source?.indexPath(for: destination), let cell = table.cellForRow(at: index) {
                    coordinator.drop(item.dragItem, intoRowAt: index, rect: cell.contentView.bounds)
                } else if let id = (item.dragItem.localObject as? BookmarkDrag)?.id, let index = source?.indexPath(for: .entry(id)) {
                    coordinator.drop(item.dragItem, toRowAt: index)
                }
            }
        }
    }
}

@MainActor private final class LiftCell: UITableViewCell {
    var lifted = false { didSet { updateLift() } }
    var marked = false { didSet { setNeedsUpdateConfiguration() } }

    // A secondary menu, not a reorder handle. A tap on the title/icon still opens
    // the item; hold anywhere on its content to lift it. Retain the folder chevron.
    private lazy var more: UIButton = {
        let button = UIButton(type: .system)
        button.setImage(UIImage(systemName: "ellipsis"), for: .normal)
        button.showsMenuAsPrimaryAction = true
        button.accessibilityIdentifier = "bookmarks.actions"
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([button.widthAnchor.constraint(equalToConstant: Design.Size.touch),
                                     button.heightAnchor.constraint(equalToConstant: Design.Size.touch)])
        return button
    }()
    private lazy var disclosure: UIImageView = {
        let image = UIImageView(image: UIImage(systemName: "chevron.forward", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)))
        image.tintColor = .tertiaryLabel; image.isAccessibilityElement = false
        image.contentMode = .scaleAspectFit
        return image
    }()
    private lazy var tools: UIStackView = {
        let stack = UIStackView(arrangedSubviews: [more, disclosure])
        stack.axis = .horizontal; stack.alignment = .center; stack.spacing = 0
        return stack
    }()
    func setActions(_ menu: UIMenu, name: String, folder: Bool) {
        more.menu = menu; more.accessibilityLabel = "Actions for " + name
        disclosure.isHidden = !folder
        tools.frame = CGRect(x: 0, y: 0, width: Design.Size.touch + (folder ? 12 : 0), height: Design.Size.touch)
        accessoryView = tools
    }

    override func dragStateDidChange(_ dragState: UITableViewCell.DragState) {
        super.dragStateDidChange(dragState)
        updateLift()
    }
    private func updateLift() {
        contentView.alpha = lifted ? 0 : 1
        // UIKit draws accessories outside contentView. They travel with the
        // logical row and must not remain behind as a second interactive ghost.
        accessoryView?.alpha = lifted ? 0 : 1
        accessoryView?.isUserInteractionEnabled = !lifted
    }
    override func updateConfiguration(using state: UICellConfigurationState) {
        super.updateConfiguration(using: state)
        var background = UIBackgroundConfiguration.listCell().updated(for: state)
        if marked {
            background.backgroundColor = tintColor.withAlphaComponent(0.22); background.strokeColor = tintColor; background.strokeWidth = 2
        } else if !state.isHighlighted, !state.isSelected { background.backgroundColor = Design.uiPanel }
        backgroundConfiguration = background
    }
    override func prepareForReuse() {
        super.prepareForReuse(); accessoryView = nil; more.menu = nil
        lifted = false; marked = false
    }
}
