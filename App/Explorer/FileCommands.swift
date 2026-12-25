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
        // The system's own command there opens the Settings app of the iPad, on the same keys.
        CommandGroup(replacing: .appSettings) { if let model { SettingsCommand(model: model) } }
        CommandGroup(after: .newItem) { if let model { NewCommands(model: model) } }
        CommandMenu("Items") { if let model { ItemCommands(model: model) } }
        CommandGroup(before: .toolbar) { if let model { ViewCommands(model: model) } }
        CommandMenu("Go") { if let model { GoCommands(model: model) } }
    }
}

private struct SettingsCommand: View {
    let model: AppModel
    var body: some View {
        Button("Settings…") { model.leavePanels { model.openSettings() } }.keyboardShortcut(",", modifiers: .command).disabled(model.unlockPrompt || model.opened != nil)
    }
}

private struct NewCommands: View {
    let model: AppModel
    var body: some View {
        Button("New Folder") { model.prompt = .newFolder }.keyboardShortcut("n", modifiers: [.command, .shift]).disabled(!model.canCreate)
        Button("New Text File") { model.prompt = .newText }.keyboardShortcut("n", modifiers: [.command, .option]).disabled(!model.canCreate)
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
        let explorer = model.destination.explorer, some = !model.selection.isEmpty && explorer
        Button(model.selecting ? "Done Selecting" : "Select Items") { Design.Motion.run { model.selecting.toggle() } }.keyboardShortcut("e", modifiers: [.command, .shift]).disabled(!explorer)
        Button("Select All Items") { model.selectAll() }.keyboardShortcut("a", modifiers: [.command, .shift]).disabled(!explorer)
        Divider()
        ForEach(Self.keys, id: \.id) { entry in
            let button = Button(entry.title) { run(entry.id) }.disabled(!some)
            if let key = entry.key { button.keyboardShortcut(key, modifiers: entry.modifiers) } else { button }
        }
        Button("Paste Items") { model.source.paste() }.keyboardShortcut("v", modifiers: [.command, .option]).disabled(!model.pasteReady)
        Divider()
        Button(model.source.removal.title) { model.source.remove(model.selectedEntries) }.keyboardShortcut(.delete, modifiers: .command).disabled(!some)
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
        Button("as Icons") { model.display.layout = .grid }.keyboardShortcut("1", modifiers: [.command, .control])
        Button("as List") { model.display.layout = .list }.keyboardShortcut("2", modifiers: [.command, .control])
        Toggle("Group by Kind", isOn: Binding(get: { model.display.grouped }, set: { model.display.grouped = $0 })).keyboardShortcut("g", modifiers: [.command, .control])
        Button("Larger Icons") { model.display.tileSize = TileSize.stepped(model.display.tileSize, larger: true) }.keyboardShortcut("=", modifiers: .command)
        Button("Smaller Icons") { model.display.tileSize = TileSize.stepped(model.display.tileSize, larger: false) }.keyboardShortcut("-", modifiers: .command)
        Divider()
    }
}

private struct GoCommands: View {
    let model: AppModel
    var body: some View {
        let explorer = model.destination.explorer
        // Explorer history only; the browser keeps its own.
        Button("Back") { model.goBack() }.keyboardShortcut("[", modifiers: .command).disabled(!model.canGoBack || !explorer)
        Button("Forward") { model.goForward() }.keyboardShortcut("]", modifiers: .command).disabled(!model.canGoForward || !explorer)
        Button("Enclosing Folder") { model.up() }.keyboardShortcut(.upArrow, modifiers: .command).disabled(!model.canGoUp)
        Divider()
        Button(model.rootName) { if explorer { model.show(.files) } else { model.leavePanels { model.leaveBrowser() } } }.keyboardShortcut("1", modifiers: .command)
        Button("Recently Deleted") { model.show(.trash) }.keyboardShortcut("2", modifiers: .command)
        Button("Browser") { model.leavePanels { model.openBrowser() } }.keyboardShortcut("3", modifiers: .command)
        // Listed only while there is something to lock: the public area never names a private library.
        if model.inVault || model.unlockPrompt {
            Divider()
            // Works from every screen, including full-screen media and the browser.
            Button("Lock Private Library") { model.panicLock() }.keyboardShortcut("l", modifiers: [.command, .shift])
        }
    }
}
