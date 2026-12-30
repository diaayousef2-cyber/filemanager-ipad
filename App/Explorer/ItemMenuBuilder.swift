import SwiftUI
import UIKit
import FileManagerCore

/// How a long list of actions becomes a menu that needs no scrolling: the most used stand in it, the rest in a few
/// submenus with plain names. The one arrangement for the menus of rows, of the selection and of the open album.
@MainActor enum ItemMenuPlan {
    /// The most used actions stand in a row of symbols at the top.
    static let quick = ["copy", "cut", "share", "info"]
    struct Submenu: Identifiable {
        let id: String, title: String, symbol: String
        var actions: [ItemAction]
    }
    /// One part of the menu, divided from the next by a line.
    struct Block: Identifiable {
        let id: String
        var title: String?
        var actions: [ItemAction] = [], submenus: [Submenu] = []
    }
    private static let places: [(id: String, title: String, symbol: String, actions: Set<String>)] = [
        ("openWith", "Open With", "arrow.up.forward.app", Set(FileKind.allCases.map { "openAs." + $0.rawValue } + ["openAs.usual"])),
        ("picture", "Picture", "photo", ["itemPicture", "itemThumbnail", "itemOriginalPicture", "thumbnail", "useAsCover", "setCover", "removeCover", "albumCover", "albumCoverEdit", "albumCoverReset"]),
        ("album", "Album", "rectangle.stack", ["addToAlbum", "moveToAlbum", "toFront", "toEnd", "itemOriginalName"]),
        ("place", "Copy & Move", "folder", ["moveTo", "copyTo", "duplicate", "group", "compress", "extractTo"]),
        ("export", "Export", "square.and.arrow.up.on.square", ["shareClean", "export", "photos", "exportDecrypted", "clipStudio"])]

    static func blocks(_ groups: [ItemActionGroup]) -> (row: [ItemAction], blocks: [Block]) {
        let all = groups.flatMap(\.actions)
        let row = quick.compactMap { id in all.first { $0.id == id } }, shownInRow = row.count > 2
        // A short menu stays as it is.
        guard all.count > 12 || all.contains(where: { $0.id.hasPrefix("openAs.") }) else {
            return (shownInRow ? row : [], groups.map { group in Block(id: group.id, title: group.title, actions: group.actions.filter { !shownInRow || !quick.contains($0.id) }) }.filter { !$0.actions.isEmpty })
        }
        var submenus = places.map { Submenu(id: $0.id, title: $0.title, symbol: $0.symbol, actions: []) }
        var original = Submenu(id: "original", title: groups.first { $0.id == "original" }?.title ?? "Original", symbol: "doc", actions: [])
        var first = Block(id: "first"), last = Block(id: "last")
        for group in groups {
            for action in group.actions where !(shownInRow && quick.contains(action.id)) {
                if let index = places.firstIndex(where: { $0.actions.contains(action.id) }), group.id != "original" || index == 0 { submenus[index].actions.append(action) }
                else if group.id == "original" { original.actions.append(action) }
                else if ["remove", "delete"].contains(group.id) { last.actions.append(action) }
                else { first.actions.append(action) }
            }
        }
        submenus.append(original)
        var folded = Block(id: "more")
        for submenu in submenus {
            // One action needs no menu of its own.
            if submenu.actions.count == 1 { first.actions.append(submenu.actions[0]) } else if !submenu.actions.isEmpty { folded.submenus.append(submenu) }
        }
        return (shownInRow ? row : [], [first, folded, last].filter { !$0.actions.isEmpty || !$0.submenus.isEmpty })
    }
}

/// `ItemActions` as UIKit menus, so the collection view combines them with its drag lift and previews.
@MainActor enum ItemMenuBuilder {
    /// - Parameter current: false once the rows or the library changed behind the open menu; then nothing runs.
    static func menu(_ groups: [ItemActionGroup], current: @escaping @MainActor () -> Bool) -> UIMenu {
        func element(_ action: ItemAction, short: Bool = false) -> UIAction {
            UIAction(title: short ? action.short ?? action.title : action.title, image: UIImage(systemName: action.symbol), attributes: action.role == .destructive ? .destructive : []) { _ in
                if current() { action.run() }
            }
        }
        let plan = ItemMenuPlan.blocks(groups)
        var children: [UIMenuElement] = []
        if !plan.row.isEmpty { children.append(UIMenu(options: .displayInline, preferredElementSize: .medium, children: plan.row.map { element($0) })) }
        for block in plan.blocks {
            let submenus = block.submenus.map { UIMenu(title: $0.title, image: UIImage(systemName: $0.symbol), children: $0.actions.map { element($0, short: true) }) }
            children.append(UIMenu(title: block.title ?? "", options: .displayInline, children: block.actions.map { element($0) } + submenus))
        }
        return UIMenu(children: children)
    }
}

/// Groups of actions as the content of a SwiftUI menu.
struct ItemActionMenu: View {
    let groups: [ItemActionGroup]
    var body: some View {
        let plan = ItemMenuPlan.blocks(groups)
        if !plan.row.isEmpty { ControlGroup { buttons(plan.row) } }
        ForEach(plan.blocks) { block in
            Section {
                buttons(block.actions)
                ForEach(block.submenus) { submenu in Menu(submenu.title, systemImage: submenu.symbol) { buttons(submenu.actions, short: true) } }
            } header: { if let title = block.title { Text(title) } }
        }
    }
    private func buttons(_ actions: [ItemAction], short: Bool = false) -> some View {
        ForEach(actions) { action in Button(short ? action.short ?? action.title : action.title, systemImage: action.symbol, role: action.role == .destructive ? .destructive : nil, action: action.run) }
    }
}
