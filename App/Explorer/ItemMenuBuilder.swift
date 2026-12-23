import UIKit
import FileManagerCore

/// `ItemActions` as UIKit menus, so the collection view combines them with its drag lift and previews.
@MainActor enum ItemMenuBuilder {
    /// The most used actions stand in a row of symbols at the top.
    private static let quick = ["copy", "cut", "share", "info"]

    /// - Parameter current: false once the rows or the library changed behind the open menu; then nothing runs.
    static func menu(_ groups: [ItemActionGroup], current: @escaping @MainActor () -> Bool) -> UIMenu {
        func element(_ action: ItemAction) -> UIAction {
            UIAction(title: action.title, image: UIImage(systemName: action.symbol), attributes: action.role == .destructive ? .destructive : []) { _ in
                if current() { action.run() }
            }
        }
        let all = groups.flatMap(\.actions)
        let row = quick.compactMap { id in all.first { $0.id == id } }
        var children: [UIMenuElement] = []
        if row.count > 2 { children.append(UIMenu(options: .displayInline, preferredElementSize: .medium, children: row.map(element))) }
        for group in groups {
            let rest = group.actions.filter { action in row.count <= 2 || !quick.contains(action.id) }
            if !rest.isEmpty { children.append(UIMenu(title: group.title ?? "", options: .displayInline, children: rest.map(element))) }
        }
        return UIMenu(children: children)
    }
}
