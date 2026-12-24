import SwiftUI
import UniformTypeIdentifiers
import FileManagerCore

extension UTType {
    static let browserBookmark = UTType(exportedAs: "local.personal.filemanager.bookmark")
}

/// A bookmark or folder carried by the finger inside the bookmarks; nothing outside the browser takes it.
struct BookmarkDrag: Identifiable, Sendable {
    let owner: UUID
    let id: UUID
}

/// A real navigation path preserves ancestry even when a folder is opened from search.
struct BrowserBookmarksPanel: View {
    @ObservedObject var model: BrowserModel
    var close: () -> Void
    @State private var path: [UUID] = []

    var body: some View {
        NavigationStack(path: $path) {
            contents(nil)
                .navigationDestination(for: UUID.self) { contents($0) }
        }
        .environment(\.insidePanel, true)
        .presentationDetents([.large]).presentationSizing(.form)
    }

    private func contents(_ folder: UUID?) -> some View {
        BookmarkFolderView(model: model, folder: folder, close: close) { target in
            guard model.bookmarks.item(target)?.isFolder == true else { return }
            path = model.bookmarks.path(to: target).map(\.id)
        }
    }
}

private struct BookmarkFolderView: View {
    @ObservedObject var model: BrowserModel
    let folder: UUID?
    var close: () -> Void
    var openFolder: (UUID) -> Void
    @State private var query = ""
    @State private var editing: BrowserBookmark?
    @State private var adding = false
    @State private var newFolder = false
    @State private var folderName = ""
    @State private var asked: Confirmation?

    private static let tint = Design.Topic.documents.color
    private var empty: Bool { query.isEmpty ? model.bookmarks.listed(in: folder).isEmpty : model.bookmarks.search(query).isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            if let error = model.error {
                NoticeBanner(error, symbol: "exclamationmark.circle", tone: .warning) { model.error = nil }.padding(.horizontal, Design.Space.l).padding(.top, Design.Space.s)
                    .accessibilityIdentifier("browser.panelError").arrives(y: -16)
            }
            if folder == nil, query.isEmpty, let page = model.currentPageURL, !model.incognito { pageCard(page) }
            BookmarkShelf(model: model, folder: folder, query: query,
                          open: { item in
                              if item.isFolder { openFolder(item.id) }
                              else if let url = item.address.flatMap(URL.init(string:)) { model.loadPage(url); close() }
                          }, edit: { editing = $0 }, remove: { item in
                              if item.isFolder { ask(item) } else { model.deleteBookmark(item.id) }
                          }, close: close)
                .overlay { if empty { nothing.allowsHitTesting(false).transition(.opacity) } }
        }
        .motion(value: empty)
        .motion(value: model.error)
        .pageBackground(Self.tint)
        .searchable(text: $query, prompt: "Search all bookmarks")
        .appNavigationTitle(folder.flatMap { model.bookmarks.item($0)?.title } ?? "Bookmarks") {
            DefaultToolbarItem(kind: .search, placement: .topBarTrailing)
            ToolbarItem(placement: .topBarTrailing) {
                Button("New Folder", systemImage: "folder.badge.plus") { folderName = ""; newFolder = true }
                    .accessibilityIdentifier("bookmarks.newFolder")
            }
            if folder == nil {
                ToolbarItem(placement: .topBarPinnedTrailing) {
                    Button(action: close) { Label("Done", systemImage: "checkmark") }.labelStyle(.iconOnly)
                        .buttonStyle(.glassProminent).buttonBorderShape(.circle).keyboardShortcut(.defaultAction)
                }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .alert("New Folder", isPresented: $newFolder) {
            TextField("Name", text: $folderName)
            Button("Create") { model.newBookmarkFolder(folderName, in: folder) }
            Button("Cancel", role: .cancel) {}
        }
        .sheet(item: $editing) { item in BookmarkEditor(model: model, existing: item) { editing = nil } }
        .sheet(isPresented: $adding) { BookmarkEditor(model: model) { adding = false } }
        .confirmation($asked)
    }

    @ViewBuilder private var nothing: some View {
        if !query.isEmpty { NoResults(query: query) }
        else if folder == nil { EmptyState("No bookmarks yet", symbol: "book", message: "Save pages you want to find again.", tint: Self.tint) }
        else { EmptyState("This folder is empty", symbol: "folder", message: "Drag bookmarks onto it, or choose it while saving one.", tint: Self.tint) }
    }

    /// The open page, with a mark that says whether it is saved.
    private func pageCard(_ url: URL) -> some View {
        let saved = model.bookmark(for: model.selectedTab)
        return Button { if let saved { editing = saved } else { adding = true } } label: {
            SiteRow(icons: model.icons, address: url.absoluteString, title: model.activeTab.title, detail: saved == nil ? "Add This Page…" : "Edit This Page’s Bookmark…") {
                Image(systemName: saved == nil ? "bookmark" : "bookmark.fill").font(Design.Typography.icon).foregroundStyle(Self.tint).contentTransition(.symbolEffect(.replace))
            }
            .padding(.horizontal, Design.Space.l).padding(.vertical, Design.Space.xs)
            .cardSurface(radius: Design.Radius.tile, tint: Self.tint)
        }
        .buttonStyle(.pressCard).hovers(radius: Design.Radius.tile)
        .motion(Design.Motion.quick, value: saved?.id)
        .padding(.horizontal, Design.Space.l).padding(.top, Design.Space.s)
        .accessibilityIdentifier("bookmarks.page")
    }

    private func ask(_ item: BrowserBookmark) {
        asked = Confirmation("Delete “\(item.title)”?", message: "This deletes the folder and all bookmarks inside it.", action: "Delete Folder") { model.deleteBookmark(item.id) }
    }
}

/// Adds the current page, or edits or deletes an existing bookmark or folder (title, address, folder).
struct BookmarkEditor: View {
    @ObservedObject var model: BrowserModel
    /// As it was when the editor opened: deleting it must not turn this into a new one.
    @State private var existing: BrowserBookmark?
    var close: () -> Void
    @State private var title: String
    @State private var address: String
    @State private var folder: UUID?

    init(model: BrowserModel, existing: BrowserBookmark? = nil, close: @escaping () -> Void) {
        self.model = model
        self.close = close
        _existing = State(initialValue: existing)
        _title = State(initialValue: existing?.title ?? model.activeTab.title)
        _address = State(initialValue: existing.map { $0.address ?? "" } ?? model.currentPageURL?.absoluteString ?? "")
        _folder = State(initialValue: existing?.parent)
    }

    private var isFolder: Bool { existing?.isFolder == true }
    private var changed: Bool { existing.map { title != $0.title || folder != $0.parent || (!$0.isFolder && address != ($0.address ?? "")) } ?? false }

    var body: some View {
        PanelSheet(existing == nil ? "Add Bookmark" : isFolder ? "Edit Folder" : "Edit Bookmark", size: .small, close: .cancel, unsaved: changed,
                   confirm: PanelAction("Save", id: "bookmark.save", action: save), onClose: close) {
            CardForm(tint: Design.Topic.documents.color) {
                BrowserPanelError(model: model)
                Section {
                    HStack(spacing: Design.Space.m) {
                        if isFolder { SymbolTile(symbol: "folder.fill", tint: Design.Topic.documents.color) } else { SiteBadge(icons: model.icons, address: address, title: title) }
                        TextField("Title", text: $title).frame(minHeight: Design.Size.touch).accessibilityIdentifier("bookmark.title")
                    }
                    if !isFolder {
                        TextField("Address", text: $address).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                            .frame(minHeight: Design.Size.touch).accessibilityIdentifier("bookmark.address")
                    }
                }
                Section("Folder") { places }
                if let existing, !existing.isFolder {
                    Section {
                        Button(role: .destructive) { model.error = nil; model.deleteBookmark(existing.id); if model.error == nil { close() } } label: {
                            RowLabel("Delete Bookmark", symbol: "trash", destructive: true).contentShape(Rectangle())
                        }
                        .accessibilityIdentifier("bookmark.delete")
                    }
                }
            }
        }
    }

    private var places: some View {
        Group {
            place("Bookmarks", id: nil, depth: 0)
            ForEach(model.bookmarks.destinations(for: existing?.id), id: \.folder.id) { entry in place(entry.folder.title, id: entry.folder.id, depth: entry.depth + 1) }
        }
        .motion(Design.Motion.quick, value: folder)
    }
    private func place(_ name: String, id: UUID?, depth: Int) -> some View {
        let chosen = folder == id
        return Button { Haptics.select(); folder = id } label: {
            HStack(spacing: Design.Space.m) {
                Image(systemName: id == nil ? "book.fill" : "folder.fill").foregroundStyle(Design.Topic.documents.color).frame(width: 24)
                Text(name).foregroundStyle(Color.primary).lineLimit(1)
                Spacer(minLength: 0)
                if chosen { Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(Design.accent).arrives(scale: 0.4) }
            }
            .padding(.leading, CGFloat(min(depth, 6)) * 18).frame(minHeight: 34).contentShape(Rectangle())
        }
        .buttonStyle(.pressCard).accessibilityAddTraits(chosen ? .isSelected : [])
    }

    private func save() {
        model.error = nil
        if let existing {
            model.editBookmark(existing.id, title: title, address: existing.isFolder ? nil : address, folder: folder)
        } else {
            model.addBookmark(title: title, address: BrowserInput.address(address)?.absoluteString ?? address, in: folder)
        }
        if model.error == nil { Haptics.success(); close() } else { Haptics.failure() }
    }
}
