import SwiftUI
import FileManagerCore

/// ⌘K: type a few letters of an action, place, setting, folder or file and press Return. Letters match in
/// order ("nf" finds New Folder); beginnings of words rank first. Items of the library follow, found by name.
struct CommandPalette: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var found: [ExplorerEntry] = []
    @State private var chosen = 0
    @FocusState private var focused: Bool

    private struct Row: Identifiable {
        let id: String, title: String, symbol: String, detail: String?, entry: ExplorerEntry?
        let run: @MainActor () -> Void
        @MainActor init(_ command: PaletteCommand) { id = "palette." + command.id; title = command.title; symbol = command.symbol; detail = command.detail; entry = nil; run = command.run }
        @MainActor init(_ entry: ExplorerEntry, _ model: AppModel) {
            id = "palette.item." + entry.id; title = entry.name; symbol = entry.kind.symbol; self.entry = entry
            detail = entry.location.map { $0.isEmpty ? model.rootName : $0 }
            run = {
                model.openedFrom = nil
                if entry.folder { model.openFolder(entry) } else { model.openItem(entry) }
            }
        }
    }

    var body: some View {
        let text = query.trimmingCharacters(in: .whitespaces), commands = matches(text), items = found.map { Row($0, model) }, rows = commands + items
        PanelSheet("Command Palette", size: .small, close: .close) {
            ScrollViewReader { reader in
                CardList {
                    if rows.isEmpty { NoResults(query: text).listRowBackground(Color.clear) }
                    if !commands.isEmpty { section(items.isEmpty ? nil : "Actions", commands, rows) }
                    if !items.isEmpty { section("Files & Folders", items, rows) }
                }
                .onChange(of: chosen) { _, index in if rows.indices.contains(index) { reader.scrollTo(rows[index].id) } }
            }
            .safeAreaInset(edge: .top, spacing: 0) { field(rows) }
        }
        .onAppear { focused = true }
        .task(id: text) { await search(text) }
        .onChange(of: text) { _, _ in chosen = 0 }
    }
    private func field(_ rows: [Row]) -> some View {
        HStack(spacing: Design.Space.s) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField("Actions, folders, files and settings", text: $query)
                .focused($focused).autocorrectionDisabled().textInputAutocapitalization(.never).submitLabel(.go)
                .onSubmit { if rows.indices.contains(chosen) { perform(rows[chosen]) } }
                .onKeyPress(.downArrow) { chosen = min(rows.count - 1, chosen + 1); return .handled }
                .onKeyPress(.upArrow) { chosen = max(0, chosen - 1); return .handled }
                .accessibilityIdentifier("palette.query")
        }
        .padding(.horizontal, Design.Space.l).frame(minHeight: Design.Size.touch)
        .floatingGlass()
        .padding(.horizontal, Design.Space.l).padding(.vertical, Design.Space.s)
    }
    private func section(_ title: String?, _ part: [Row], _ all: [Row]) -> some View {
        Section {
            ForEach(part) { row in
                Button { perform(row) } label: { label(row) }
                    .listRowBackground(all.indices.contains(chosen) && all[chosen].id == row.id ? Design.accent.opacity(0.14) : Design.panel)
                    .accessibilityIdentifier(row.id)
            }
        } header: { if let title { Text(title) } }
    }
    private func label(_ row: Row) -> some View {
        HStack(spacing: Design.Space.m) {
            if let entry = row.entry {
                ExplorerArtworkImage(entry: entry, artwork: nil, style: TileStyle(obscured: model.obscured, session: model.presentationID, pictureSide: 36), model: model, symbolSize: 18)
                    .frame(width: 36, height: 36)
            } else { SymbolTile(symbol: row.symbol, filled: false) }
            Text(row.title).foregroundStyle(Color.primary).lineLimit(1)
            Spacer(minLength: Design.Space.s)
            if let detail = row.detail { Text(detail).font(.caption).foregroundStyle(Color.secondary).lineLimit(1).truncationMode(.middle) }
        }
        .frame(minHeight: 36).contentShape(Rectangle())
    }

    private func perform(_ row: Row) {
        let token = model.epoch
        dismiss()
        // Run after the sheet starts closing, but never across a lock or library switch.
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            guard token == model.epoch else { return }
            row.run()
        }
    }
    private func matches(_ text: String) -> [Row] {
        let all = PaletteCommand.all(model)
        guard !text.isEmpty else { return all.filter(\.suggested).map { Row($0) } }
        return all.compactMap { command in FuzzyMatch.score(command.title, text).map { (command, $0) } }
            .sorted { $0.1 > $1.1 }.prefix(12).map { Row($0.0) }
    }
    /// Folders first, then what begins with the text.
    private func search(_ text: String) async {
        guard text.count > 1 else { found = []; return }
        do {
            try await Task.sleep(for: .milliseconds(160))
            let entries = try await SearchSource.find(ItemQuery(text: text), privately: model.listsVault, vault: model.vault, store: model.publicStore, hidden: model.showHiddenFiles)
            let best = try await BackgroundWork.run {
                entries.compactMap { entry in FuzzyMatch.score(entry.name, text).map { (entry, $0 + (entry.folder ? 40 : 0)) } }.sorted { $0.1 > $1.1 }.prefix(20).map(\.0)
            }
            found = best
        } catch { if !Task.isCancelled { found = [] } }
    }
}

/// What the palette offers besides files and folders.
@MainActor private struct PaletteCommand {
    let id: String
    let title: String
    let symbol: String
    var detail: String? = nil
    /// Shown before anything is typed.
    var suggested = true
    let run: @MainActor () -> Void

    static func all(_ model: AppModel) -> [Self] {
        let m = model
        var list: [Self] = []
        if m.destination.explorer, !m.selection.isEmpty {
            let count = Format.count(m.selection.count, "item")
            list += ItemActions.forSelection(m).flatMap(\.actions).map { Self(id: $0.id, title: $0.title, symbol: $0.symbol, detail: count, suggested: !$0.id.hasPrefix("openAs."), run: $0.run) }
        }
        if m.destination.explorer { list += ItemActions.adding(m).flatMap(\.actions).map { Self(id: $0.id, title: $0.title, symbol: $0.symbol, detail: $0.id.hasPrefix("import") ? m.importTargetName : nil, run: $0.run) } }
        if m.destination.explorer { list += m.source.ownActions().flatMap(\.actions).map { Self(id: "place." + $0.id, title: $0.title, symbol: $0.symbol, detail: m.title, suggested: false, run: $0.run) } }
        if let title = m.undoTitle { list.append(Self(id: "undo", title: title, symbol: "arrow.uturn.backward", detail: "⌘Z") { m.undo() }) }
        if let title = m.redoTitle { list.append(Self(id: "redo", title: title, symbol: "arrow.uturn.forward", detail: "⇧⌘Z") { m.redo() }) }
        list += places(m)
        if m.destination.explorer { list += view(m) }
        list += SettingsEntry.all.filter { m.inVault || !($0.privateOnly || $0.page.privateOnly) }.map { entry in
            Self(id: "setting." + entry.id, title: entry.title, symbol: entry.page.symbol, detail: "Settings", suggested: false) { m.openSettings(entry.opens) }
        }
        if m.inVault { list.append(Self(id: "lock", title: "Lock Private Library", symbol: "lock.fill") { m.lock() }) }
        return list
    }
    private static func places(_ m: AppModel) -> [Self] {
        var list = [
            Self(id: "files", title: m.rootName, symbol: m.inVault ? "lock.shield" : "house", detail: m.explorerInFront ? "⌘1" : "⌥⌘1") { if m.explorerInFront { m.show(.files) } else { m.leaveBrowser() } },
            Self(id: "trash", title: "Recently Deleted", symbol: "trash", detail: m.explorerInFront ? "⌘2" : "⌥⌘2") { m.show(.trash) },
            Self(id: "browser", title: "Browser", symbol: "globe", detail: m.explorerInFront ? "⌘3" : nil) { m.openBrowser() },
            Self(id: "playlists", title: "Albums", symbol: "rectangle.stack") { m.showAlbums() },
            Self(id: "pictureGroups", title: "Picture Groups", symbol: "rectangle.on.rectangle.angled") { m.pictureGroupsShown = true },
            Self(id: "operations", title: "Operations", symbol: "list.bullet.rectangle") { m.operationsShown = true },
            Self(id: "settings", title: "Settings", symbol: "gearshape", detail: "⌥⌘,") { m.openSettings() }
        ]
        if m.beside != nil || m.canStandBeside {
            list.append(Self(id: "beside", title: m.beside == nil ? "Files and Browser Side by Side" : "End Side by Side", symbol: "rectangle.split.2x1", detail: "⌥⌘3") { m.toggleBeside() })
        }
        if let split = m.beside, m.bothShown { list.append(Self(id: "beside.swap", title: "Swap Files and Browser", symbol: "arrow.left.arrow.right") { m.openBeside(split.used, leading: split.leading != split.used) }) }
        if m.canGoUp { list.append(Self(id: "up", title: "Enclosing Folder", symbol: "chevron.up", detail: "⌘↑") { m.up() }) }
        if m.canGoBack { list.append(Self(id: "back", title: "Back", symbol: "chevron.backward", detail: "⌘[") { m.goBack() }) }
        if m.canGoForward { list.append(Self(id: "forward", title: "Forward", symbol: "chevron.forward", detail: "⌘]") { m.goForward() }) }
        return list
    }
    private static func view(_ m: AppModel) -> [Self] {
        let display = m.display, source = m.source
        var list = [
            Self(id: "search", title: "Search", symbol: "magnifyingglass", detail: "⌘F") { m.searchFocusRequest += 1 },
            Self(id: "select", title: "Select Items", symbol: "checkmark.circle") { Design.Motion.run { m.selecting = true } },
            Self(id: "icons", title: "View as Icons", symbol: "square.grid.2x2") { m.display.layout = .grid },
            Self(id: "list", title: "View as List", symbol: "list.bullet") { m.display.layout = .list },
            Self(id: "extensions", title: display.showExtensions ? "Hide File Extensions" : "Show File Extensions", symbol: "textformat", suggested: false) { m.display.showExtensions.toggle() },
            Self(id: "refresh", title: "Refresh", symbol: "arrow.clockwise", suggested: false) { Task { await m.refresh() } }
        ]
        if source.abilities.contains(.group) {
            list.append(Self(id: "grouping", title: display.grouped ? "Stop Grouping by Kind" : "Group by Kind", symbol: "square.grid.3x1.below.line.grid.1x2", suggested: false) { m.display.grouped.toggle() })
        }
        list += source.sortKeys.map { key in Self(id: "sort." + key.rawValue, title: "Sort by " + source.sortTitle(key), symbol: key.symbol, suggested: false) { m.display.sort = key } }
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
