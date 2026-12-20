import SwiftUI
import FileManagerCore

/// Menu commands for an attached keyboard, listed in the ⌘ overlay. Copy, Cut, Paste and
/// Select All use the standard Edit commands (⌘C, ⌘X, ⌘V, ⌘A) through the explorer's
/// responder, so text fields keep their own behavior.
struct FileCommands: Commands {
    @FocusedObject private var model: AppModel?
    private var hasSelection: Bool { model?.selection.isEmpty == false }
    private var explorer: Bool { model?.destination.explorer == true }
    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("New Folder") { model?.prompt = .newFolder }.keyboardShortcut("n", modifiers: [.command, .shift]).disabled(model?.canCreate != true)
            Button("New Text File") { model?.prompt = .newText }.keyboardShortcut("n", modifiers: [.command, .option]).disabled(model?.canCreate != true)
            Button("Import from Files…") { model?.presentFileImporter() }.keyboardShortcut("o", modifiers: [.command, .shift]).disabled(model?.canImport != true)
            Button("Import from Photos…") { model?.importingPhotos = true }.keyboardShortcut("o", modifiers: [.command, .shift, .option]).disabled(model?.canImport != true)
            Divider()
            Button("Command Palette…") { model?.showPalette() }.keyboardShortcut("k", modifiers: .command)
        }
        CommandMenu("Items") {
            Button(model?.selecting == true ? "Done Selecting" : "Select Items") { model?.selecting.toggle() }.keyboardShortcut("e", modifiers: [.command, .shift]).disabled(!explorer)
            Button("Select All Items") { model?.selectAll() }.keyboardShortcut("a", modifiers: [.command, .shift]).disabled(!explorer)
            Divider()
            Button("Get Info") { if let model { model.sheet = .info(model.selectedEntries) } }.keyboardShortcut("i", modifiers: .command).disabled(!hasSelection)
            Button("Rename…") { if let model, let item = model.selectedEntries.first, model.selection.count == 1, !item.anchor, !item.inTrash { model.prompt = .rename(item) } }
                .disabled(model?.selection.count != 1)
            Button("Duplicate") { if let model { model.duplicate(model.selectedEntries) } }.keyboardShortcut("d", modifiers: .command).disabled(!hasSelection)
            Button("Move To…") { if let model { model.sheet = .destination(DestinationRequest(items: model.selectedEntries, mode: .move)) } }
                .keyboardShortcut("m", modifiers: [.command, .shift]).disabled(!hasSelection || model?.selectedEntries.contains(where: \.anchor) == true)
            Button("Copy To…") { if let model { model.sheet = .destination(DestinationRequest(items: model.selectedEntries, mode: .copy)) } }
                .keyboardShortcut("c", modifiers: [.command, .shift]).disabled(!hasSelection)
            Button("Rename Items…") { if let model { model.sheet = .batchRename(model.selectedEntries) } }.disabled((model?.selection.count ?? 0) < 2)
            Button("Share…") { if let model { model.share(model.selectedEntries) } }.keyboardShortcut("s", modifiers: [.command, .option]).disabled(!hasSelection)
            Button("Export to Files…") { if let model { model.exportToFiles(model.selectedEntries) } }.keyboardShortcut("e", modifiers: [.command, .option]).disabled(!hasSelection)
            Button("Save to Photos") { if let model { model.saveToPhotos(model.selectedEntries) } }.disabled(model?.selectedEntries.contains(where: \.photosCompatible) != true)
            Button("Paste Items") { model?.paste() }.keyboardShortcut("v", modifiers: [.command, .option]).disabled(model?.canPaste != true)
            Divider()
            Button("Move to Recently Deleted") { if let model { model.delete(model.selectedEntries) } }.keyboardShortcut(.delete, modifiers: .command).disabled(!hasSelection)
            Divider()
            Button("Refresh") { Task { await model?.refresh() } }.keyboardShortcut("r", modifiers: [.command, .shift]).disabled(!explorer)
            Button("Operations") { model?.operations.shown = true }.keyboardShortcut("o", modifiers: [.command, .option])
        }
        CommandGroup(before: .toolbar) {
            Button("as Icons") { model?.layout = .grid }.keyboardShortcut("1", modifiers: [.command, .control])
            Button("as List") { model?.layout = .list }.keyboardShortcut("2", modifiers: [.command, .control])
            Toggle("Group by Kind", isOn: Binding(get: { model?.groupByKind ?? false }, set: { model?.groupByKind = $0 }))
                .keyboardShortcut("g", modifiers: [.command, .control])
            Button("Larger Icons") { if let model { model.tileSize = ViewOptionsMenu.clamp(model.tileSize + 20) } }.keyboardShortcut("=", modifiers: .command)
            Button("Smaller Icons") { if let model { model.tileSize = ViewOptionsMenu.clamp(model.tileSize - 20) } }.keyboardShortcut("-", modifiers: .command)
            Divider()
        }
        CommandMenu("Go") {
            // Explorer history only; the browser keeps its own.
            Button("Back") { model?.goBack() }.keyboardShortcut("[", modifiers: .command).disabled(model?.canGoBack != true || !explorer)
            Button("Forward") { model?.goForward() }.keyboardShortcut("]", modifiers: .command).disabled(model?.canGoForward != true || !explorer)
            Button("Enclosing Folder") { model?.up() }.keyboardShortcut(.upArrow, modifiers: .command).disabled(model?.canGoUp != true)
            Divider()
            Button(model?.inVault == true ? "Private Library" : "My Files") { model?.show(.files) }.keyboardShortcut("1", modifiers: .command)
            Button("Recently Deleted") { model?.show(.trash) }.keyboardShortcut("2", modifiers: .command)
            Button("Browser") { model?.show(.browser) }.keyboardShortcut("3", modifiers: .command)
            Button("Settings") { model?.openSettings() }.keyboardShortcut(",", modifiers: .command)
            // Listed only while there is something to lock: the public area never names a private library.
            if model?.inVault == true || model?.unlockPrompt == true {
                Divider()
                // Works from every screen, including full-screen media and the browser.
                Button("Lock Private Library") { model?.panicLock() }.keyboardShortcut("l", modifiers: [.command, .shift])
            }
        }
    }
}
