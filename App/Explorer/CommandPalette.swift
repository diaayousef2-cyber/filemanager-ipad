import SwiftUI
import FileManagerCore

/// ⌘K: type a few letters of any action, place or setting and press Return. Letters match in
/// order ("nf" finds New Folder); earlier and word-start matches rank first.
struct CommandPalette: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @FocusState private var focused: Bool
    struct Command: Identifiable {
        let id: String
        let title: String
        let symbol: String
        var detail: String? = nil
        let run: @MainActor () -> Void
    }
    var body: some View {
        NavigationStack {
            List {
                let found = matches
                if found.isEmpty { ContentUnavailableView.search(text: query) }
                ForEach(found) { command in
                    Button { perform(command) } label: {
                        HStack(spacing: Design.Space.m) {
                            Image(systemName: command.symbol).foregroundStyle(Design.accent).frame(width: 28)
                            Text(command.title).foregroundStyle(.primary)
                            Spacer()
                            if let detail = command.detail { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                        }
                        .frame(minHeight: Design.Size.touch)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("palette." + command.id)
                }
            }
            .listStyle(.plain)
            .safeAreaInset(edge: .top) {
                TextField("Actions, folders and settings", text: $query)
                    .textFieldStyle(.roundedBorder).focused($focused).autocorrectionDisabled().textInputAutocapitalization(.never)
                    .submitLabel(.go).onSubmit { if let first = matches.first { perform(first) } }
                    .padding(.horizontal, Design.Space.l).padding(.vertical, Design.Space.s)
                    .accessibilityIdentifier("palette.query")
            }
            .navigationTitle("Command Palette").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
            .onAppear { focused = true }
        }
        .presentationDetents([.medium, .large])
    }
    private func perform(_ command: Command) {
        let token = model.epoch
        dismiss()
        // Run after the sheet starts closing, but never across a lock or library switch.
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, token == model.epoch else { return }
            command.run()
        }
    }
    private var matches: [Command] {
        let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
        let all = commands
        guard !needle.isEmpty else { return all }
        return all.compactMap { command in Self.score(command.title.lowercased(), needle).map { (command, $0) } }
            .sorted { $0.1 > $1.1 }.map(\.0)
    }
    /// Subsequence match score, or nil when the letters do not appear in order.
    static func score(_ text: String, _ needle: String) -> Int? {
        var score = 0, cursor = text.startIndex, previous: String.Index?
        for character in needle {
            guard let found = text[cursor...].firstIndex(of: character) else { return nil }
            if found == text.startIndex || text[text.index(before: found)] == " " { score += 8 }
            if let previous, text.index(after: previous) == found { score += 4 }
            score -= text.distance(from: cursor, to: found)
            previous = found; cursor = text.index(after: found)
        }
        return score
    }
    private var commands: [Command] {
        let m = model
        var list: [Command] = []
        if m.canCreate {
            list.append(Command(id: "newFolder", title: "New Folder", symbol: "folder.badge.plus") { m.prompt = .newFolder })
            list.append(Command(id: "newText", title: "New Text File", symbol: "square.and.pencil") { m.prompt = .newText })
        }
        if m.canImport {
            list.append(Command(id: "importFiles", title: "Import from Files", symbol: "folder", detail: m.importTargetName) { m.presentFileImporter() })
            list.append(Command(id: "importFolder", title: "Import Folder", symbol: "folder.badge.plus", detail: m.importTargetName) { m.presentFolderImporter() })
            list.append(Command(id: "importPhotos", title: "Import from Photos", symbol: "photo.on.rectangle", detail: m.importTargetName) { m.importingPhotos = true })
        }
        if m.canPaste { list.append(Command(id: "paste", title: "Paste Items Here", symbol: "doc.on.clipboard") { m.paste() }) }
        if let title = m.undoTitle { list.append(Command(id: "undo", title: title, symbol: "arrow.uturn.backward", detail: "⌘Z") { m.undo() }) }
        if let title = m.redoTitle { list.append(Command(id: "redo", title: title, symbol: "arrow.uturn.forward", detail: "⇧⌘Z") { m.redo() }) }
        list.append(Command(id: "operations", title: "Operations", symbol: "list.bullet.rectangle") { m.operations.shown = true })
        list += [
            Command(id: "files", title: m.rootName, symbol: m.inVault ? "lock.shield" : "folder", detail: "⌘1") { m.show(.files) },
            Command(id: "trash", title: "Recently Deleted", symbol: "trash", detail: "⌘2") { m.show(.trash) },
            Command(id: "browser", title: "Browser", symbol: "globe", detail: "⌘3") { m.show(.browser) },
            Command(id: "settings", title: "Settings", symbol: "gearshape", detail: "⌘,") { m.openSettings() },
            Command(id: "icons", title: "View as Icons", symbol: "square.grid.2x2") { m.layout = .grid },
            Command(id: "list", title: "View as List", symbol: "list.bullet") { m.layout = .list },
            Command(id: "group", title: m.groupByKind ? "Stop Grouping by Kind" : "Group by Kind", symbol: "square.grid.3x1.below.line.grid.1x2") { m.groupByKind.toggle() },
            Command(id: "extensions", title: m.showExtensions ? "Hide File Extensions" : "Show File Extensions", symbol: "textformat") { m.showExtensions.toggle() },
            Command(id: "select", title: "Select Items", symbol: "checkmark.circle") { m.selecting = true },
            Command(id: "playlists", title: "Albums", symbol: "rectangle.stack") { m.playlistLibrary = true },
            Command(id: "pictureGroups", title: "Picture Groups", symbol: "rectangle.on.rectangle.angled") { m.pictureGroupsShown = true },
            Command(id: "refresh", title: "Refresh", symbol: "arrow.clockwise") { Task { await m.refresh() } },
        ]
        if m.destination.explorer { list.append(Command(id: "search", title: "Search", symbol: "magnifyingglass", detail: "⌘F") { m.searchFocusRequest += 1 }) }
        if m.canGoBack { list.append(Command(id: "back", title: "Back", symbol: "chevron.backward") { m.goBack() }) }
        if m.canGoForward { list.append(Command(id: "forward", title: "Forward", symbol: "chevron.forward") { m.goForward() }) }
        let selected = m.selectedEntries
        if !selected.isEmpty {
            let count = AppModel.count(selected.count, "item")
            list += [
                Command(id: "share", title: "Share Selection", symbol: "square.and.arrow.up", detail: count) { m.share(selected) },
                Command(id: "move", title: "Move Selection To…", symbol: "folder", detail: count) { m.sheet = .destination(DestinationRequest(items: selected, mode: .move)) },
                Command(id: "copyTo", title: "Copy Selection To…", symbol: "doc.on.doc", detail: count) { m.sheet = .destination(DestinationRequest(items: selected, mode: .copy)) },
                Command(id: "batchRename", title: "Rename Selection…", symbol: "character.cursor.ibeam", detail: count) { m.sheet = .batchRename(selected) },
                Command(id: "export", title: "Export Selection to Files", symbol: "folder.badge.plus", detail: count) { m.exportToFiles(selected) },
                Command(id: "duplicate", title: "Duplicate Selection", symbol: "plus.square.on.square", detail: count) { m.duplicate(selected) },
                Command(id: "delete", title: "Move Selection to Recently Deleted", symbol: "trash", detail: count) { m.delete(selected) },
            ]
            if selected.allSatisfy({ m.albumReference($0) != nil }) {
                list.append(Command(id: "addToAlbum", title: "Add Selection to Album", symbol: "rectangle.stack.badge.plus", detail: count) { m.playlistCandidate = AlbumDestinationRequest(entries: selected) })
            }
            if selected.contains(where: \.photosCompatible) {
                list.append(Command(id: "photos", title: "Save Selection to Photos", symbol: "photo.badge.arrow.down", detail: count) { m.saveToPhotos(selected) })
            }
        }
        if m.inVault { list.append(Command(id: "lock", title: "Lock Private Library", symbol: "lock.fill") { m.lock() }) }
        return list
    }
}

extension AppModel {
    /// ⌘K, only where a sheet can appear (not over a preview, a player or the passcode screen).
    func showPalette() {
        guard opened == nil, !stage.state.covering, !unlockPrompt, sheet == nil else { return }
        paletteShown = true
    }
}
