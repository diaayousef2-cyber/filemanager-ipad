import SwiftUI
import FileManagerCore

/// Menu commands for an attached keyboard, listed in the ⌘ overlay. Copy, Cut, Paste and
/// Select All use the standard Edit commands (⌘C, ⌘X, ⌘V, ⌘A) through the explorer's
/// responder, so text fields keep their own behavior. Each group is a view of its own: only view
/// bodies are certain to follow the model.
struct FileCommands: Commands {
    @FocusedObject private var model: AppModel?
    var body: some Commands {
        // With several windows iPadOS adds Close Window here, on the keys that close a tab in the browser.
        CommandGroup(replacing: .saveItem) {}
        // iPadOS keeps a command of its own on ⌘, that opens the iPad's Settings app. No app gets these keys, and a
        // second command on them makes iPadOS drop the whole menu it stands in. Hence ⌥⌘, for the app's own (see `SettingsCommand`).
        CommandGroup(replacing: .appSettings) {}
        CommandGroup(after: .newItem) { if let model { NewCommands(model: model) } }
        CommandMenu("Items") { if let model { ItemCommands(model: model) } }
        CommandGroup(before: .toolbar) { if let model { ViewCommands(model: model) } }
        CommandMenu("Go") { if let model { GoCommands(model: model) } }
    }
}

extension AppModel {
    /// The folder or album itself is what one looks at: commands on its items, and its keys, count only then.
    var folderInFront: Bool { explorerInFront && !obscured && !unlockPrompt && !settingsShown && opened == nil }
    /// Asked as a command runs: menus do not hear of a film or a panel that comes over the folder.
    func onItems(_ run: () -> Void) { if folderInFront, stage.fullItem == nil, corners.panels.isEmpty { run() } }
}

private struct SettingsCommand: View {
    let model: AppModel
    var body: some View {
        Button("Settings…") { model.leavePanels { model.openSettings() } }.keyboardShortcut(",", modifiers: [.command, .option])
            .disabled(model.unlockPrompt || model.opened != nil)
    }
}

private struct NewCommands: View {
    let model: AppModel
    var body: some View {
        let explorer = model.explorerInFront
        Button("New Folder") { model.prompt = .newFolder }.keyboardShortcut("n", modifiers: [.command, .shift]).disabled(!explorer || !model.canCreate)
        Button("New Text File") { model.prompt = .newText }.keyboardShortcut("n", modifiers: [.command, .option]).disabled(!explorer || !model.canCreate)
        Button("Import from Files…") { model.presentFileImporter() }.keyboardShortcut("o", modifiers: [.command, .shift]).disabled(!model.canImport)
        Button("Import from Photos…") { model.importingPhotos = true }.keyboardShortcut("o", modifiers: [.command, .shift, .option]).disabled(!model.canImport)
        Divider()
        if model.canOpenWindows {
            Button("Open in New Window") { model.openInNewWindow() }.keyboardShortcut("o", modifiers: [.command, .control]).disabled(model.unlockPrompt)
        }
        Button("Command Palette…") { model.showPalette() }.keyboardShortcut("k", modifiers: .command)
    }
}

private struct ItemCommands: View {
    let model: AppModel
    /// Shortcuts of actions on the selection; the actions themselves are `ItemActions`.
    private static let keys: [(id: String, title: String, key: KeyEquivalent?, modifiers: EventModifiers)] = [
        ("info", "Get Info", "i", .command), ("rename", "Rename…", nil, []), ("batchRename", "Rename Items…", nil, []), ("duplicate", "Duplicate", "d", .command),
        ("moveTo", "Move To…", "m", [.command, .shift]), ("copyTo", "Copy To…", "c", [.command, .shift]),
        ("share", "Share…", "s", [.command, .option]), ("export", "Export to Files…", "e", [.command, .option]), ("photos", "Save to Photos", nil, [])
    ]
    var body: some View {
        let explorer = model.folderInFront, some = !model.selection.isEmpty && explorer
        Button(model.selecting ? "Done Selecting" : "Select Items") { Design.Motion.run { model.selecting.toggle() } }.keyboardShortcut("e", modifiers: [.command, .shift]).disabled(!explorer)
        Button("Select All Items") { model.selectAll() }.keyboardShortcut("a", modifiers: [.command, .shift]).disabled(!explorer)
        Divider()
        ForEach(Self.keys, id: \.id) { entry in
            let button = Button(entry.title) { model.onItems { run(entry.id) } }.disabled(!some)
            if let key = entry.key { button.keyboardShortcut(key, modifiers: entry.modifiers) } else { button }
        }
        Button("Paste Items") { model.onItems { model.source.paste() } }.keyboardShortcut("v", modifiers: [.command, .option]).disabled(!explorer || !model.pasteReady)
        Divider()
        Button(model.source.removal.title) { model.onItems { model.source.remove(model.selectedEntries) } }.keyboardShortcut(.delete, modifiers: .command).disabled(!some)
        Divider()
        Button("Refresh") { Task { await model.refresh() } }.keyboardShortcut("r", modifiers: [.command, .shift]).disabled(!explorer)
        Button("Operations") { model.operationsShown = true }.keyboardShortcut("o", modifiers: [.command, .option])
    }
    /// Only what the selected rows allow; anything else does nothing.
    private func run(_ id: String) {
        ItemActions.groups(for: model.selectedEntries, model: model).flatMap(\.actions).first { $0.id == id }?.run()
    }
}

private struct ViewCommands: View {
    let model: AppModel
    var body: some View {
        // Not over a website: there the same keys make the page larger and smaller.
        Group {
            Button("as Icons") { model.display.layout = .grid }.keyboardShortcut("1", modifiers: [.command, .control])
            Button("as List") { model.display.layout = .list }.keyboardShortcut("2", modifiers: [.command, .control])
            Toggle("Group by Kind", isOn: Binding(get: { model.display.grouped }, set: { model.display.grouped = $0 })).keyboardShortcut("g", modifiers: [.command, .control])
            Button("Larger Icons") { model.display.tileSize = TileSize.stepped(model.display.tileSize, larger: true) }.keyboardShortcut("=", modifiers: .command)
            Button("Smaller Icons") { model.display.tileSize = TileSize.stepped(model.display.tileSize, larger: false) }.keyboardShortcut("-", modifiers: .command)
        }
        .disabled(!model.folderInFront)
        Divider()
    }
}

private struct GoCommands: View {
    let model: AppModel
    var body: some View {
        let explorer = model.explorerInFront, front = model.folderInFront
        // In the browser Command and a number are its tabs.
        let places: EventModifiers = explorer ? .command : [.command, .option]
        // A page of Settings or a document first, then the history of the explorer. The browser keeps its own on this key, and a
        // disabled command would still keep the key from it.
        let page = !model.corners.pages.isEmpty && (explorer || model.beside == nil)
        Button("Back") { if !(page && model.corners.pages.back()), front { model.goBack() } }
            .keyboardShortcut(explorer || page ? KeyboardShortcut("[", modifiers: .command) : nil).disabled(!page && !(front && model.canGoBack))
        Button("Forward") { model.goForward() }.keyboardShortcut(front ? KeyboardShortcut("]", modifiers: .command) : nil).disabled(!model.canGoForward || !front)
        Button("Enclosing Folder") { model.up() }.keyboardShortcut(.upArrow, modifiers: .command).disabled(!model.canGoUp || !front)
        Divider()
        Button(model.rootName) { if explorer { model.show(.files) } else { model.leavePanels { model.leaveBrowser() } } }.keyboardShortcut("1", modifiers: places)
        Button("Recently Deleted") { model.show(.trash) }.keyboardShortcut("2", modifiers: places)
        if explorer { Button("Browser") { model.leavePanels { model.openBrowser() } }.keyboardShortcut("3", modifiers: .command) }
        Button(model.beside == nil ? "Files and Browser Side by Side" : "End Side by Side") { model.leavePanels { model.toggleBeside() } }
            .keyboardShortcut("3", modifiers: [.command, .option]).disabled(model.beside == nil && !model.canStandBeside)
        SettingsCommand(model: model)
        // Listed only while there is something to lock: the public area never names a private library.
        if model.inVault || model.unlockPrompt {
            Divider()
            // Works from every screen, including full-screen media and the browser.
            Button("Lock Private Library") { model.panicLock() }.keyboardShortcut("l", modifiers: [.command, .shift])
        }
    }
}
