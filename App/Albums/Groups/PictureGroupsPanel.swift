import SwiftUI
import FileManagerCore

/// The toolbar button beside Albums: the picture groups of the open library.
struct PictureGroupsToolbarButton: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        Button { model.pictureGroupsShown = true } label: { Label("Picture Groups", systemImage: "rectangle.on.rectangle.angled") }
            .accessibilityLabel("Picture groups").accessibilityIdentifier("pictureGroups.open")
    }
}

/// Saved picture groups: save the pictures on screen, open a group (in place of the pictures on
/// screen or beside them), and rename, reorder, edit, duplicate or delete groups.
struct PictureGroupsPanel: View {
    @EnvironmentObject private var model: AppModel
    @State private var naming = false
    @State private var name = ""
    @State private var opening: PictureGroup?
    @State private var renaming: PictureGroup?
    @State private var question: Confirmation?
    @State private var editing: UUID?
    @State private var query = ""

    var body: some View {
        PanelSheet("Picture Groups", size: .large, close: .done) {
            content
                .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Find a group")
                .navigationDestination(item: $editing) { id in PictureGroupDetailView(id: id, opening: $opening) }
                .toolbar { ToolbarItem(placement: .topBarTrailing) { if model.pictureGroups.count > 1, query.isEmpty { EditButton() } } }
                .alert("Save as a Group", isPresented: $naming) {
                    TextField("Name", text: $name).accessibilityIdentifier("pictureGroups.name")
                    Button("Cancel", role: .cancel) {}
                    Button("Save") { model.saveCurrentPictures(name: name) }
                } message: { Text(Format.count(onScreen, "picture") + " on screen and on the shelf.") }
                .alert("Rename Group", isPresented: .present($renaming), presenting: renaming) { group in
                    TextField("Name", text: $name)
                    Button("Cancel", role: .cancel) {}
                    Button("Save") { rename(group.id) }
                }
                .confirmation($question)
                .modifier(OpenGroupDialog(opening: $opening))
        }
        .task { await model.loadPictureGroups() }
    }
    private var onScreen: Int { model.stage.pictureCount }
    private var filtered: [PictureGroup] { query.isEmpty ? model.pictureGroups : model.pictureGroups.filter { $0.name.localizedStandardContains(query) } }

    @ViewBuilder private var content: some View {
        switch model.pictureGroupsState {
        case .unread, .loading: LoadingState("Reading groups…")
        case .failed: FailureState("Groups Can’t Be Read", message: "The saved groups were not changed.") { Task { await model.loadPictureGroups(force: true) } }
        case .loaded:
            if model.pictureGroups.isEmpty {
                EmptyState("No Picture Groups", symbol: "rectangle.on.rectangle.angled",
                           message: onScreen == 0 ? "Open some videos or photos as pictures, then save them here to open them together later." : "A group opens its pictures where they were, playing as they were.") {
                    if onScreen > 0 { saveButton.primaryAction() }
                }
            } else if filtered.isEmpty { NoResults(query: query) } else { list }
        }
    }
    private var saveButton: some View {
        Button("Save " + Format.count(onScreen, "Picture") + " as a Group", systemImage: "plus.rectangle.on.rectangle") { askName() }
            .disabled(onScreen == 0).accessibilityIdentifier("pictureGroups.save")
    }
    private func askName() { name = PictureGroups.suggestedName(model.pictureGroups); naming = true }

    private var list: some View {
        let shown = filtered
        return CardList {
            if query.isEmpty {
                Section {
                    Button { askName() } label: {
                        RowLabel(onScreen == 0 ? "Save Pictures as a Group" : "Save " + Format.count(onScreen, "Picture") + " as a Group",
                                 detail: onScreen == 0 ? "Open some pictures first." : "Places, sizes, speed, loops, sound and look.", symbol: "plus.rectangle.on.rectangle", filled: false)
                    }
                    .disabled(onScreen == 0).accessibilityIdentifier("pictureGroups.save")
                }
            }
            Section {
                ForEach(shown) { group in row(group) }
                    .onMove { from, to in
                        guard query.isEmpty else { return }
                        var next = model.pictureGroups
                    if PictureGroupRowEdit.move(&next, shown: shown.map(\.id), from: from, to: to) { model.savePictureGroups(next) }
                    }
                    .onDelete { offsets in delete(offsets.compactMap { shown.indices.contains($0) ? shown[$0] : nil }) }
            } header: { Text(Format.count(shown.count, "group")) }
        }
        .motion(value: model.pictureGroups.map(\.id))
    }
    private func row(_ group: PictureGroup) -> some View {
        HStack(spacing: Design.Space.m) {
            Button { opening = group } label: {
                HStack(spacing: Design.Space.m) {
                    PictureGroupCoverView(group: group).frame(width: group.cover.member == nil ? 108 : 68, height: 68)
                    VStack(alignment: .leading, spacing: Design.Space.xxs) {
                        Text(group.name).font(Design.Typography.row).foregroundStyle(.primary).lineLimit(1)
                        Text(PictureGroupSummary.line(group)).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.pressCard).accessibilityIdentifier("pictureGroups.group." + group.name)
            IconButton("Edit " + group.name, symbol: "info.circle") { editing = group.id }
        }
        .contextMenu { actions(group) }
        .swipeActions(edge: .leading) { Button("Rename", systemImage: "pencil") { ask(group) }.tint(Design.accent) }
        .swipeActions { SwipeRemove("Delete") { delete([group]) } }
    }
    @ViewBuilder private func actions(_ group: PictureGroup) -> some View {
        Button("Open…", systemImage: "play.rectangle") { opening = group }
        if onScreen > 0 { Button("Add to the Pictures on Screen", systemImage: "plus.rectangle.on.rectangle") { model.openPictureGroup(group.id, replacing: false) } }
        Button("Open on the Shelf", systemImage: "rectangle.stack") { model.openPictureGroup(group.id, replacing: false, shelf: true) }
        Divider()
        Button("Rename", systemImage: "pencil") { ask(group) }
        Button("Edit Group…", systemImage: "slider.horizontal.3") { editing = group.id }
        if onScreen > 0 { Button("Replace with the Pictures on Screen…", systemImage: "arrow.triangle.2.circlepath") { question = model.replacing(group) } }
        Button("Duplicate", systemImage: "plus.square.on.square") { model.duplicatePictureGroup(group.id) }
        Divider()
        Button("Delete…", systemImage: "trash", role: .destructive) { delete([group]) }
    }
    private func ask(_ group: PictureGroup) { name = group.name; renaming = group }
    private func rename(_ id: UUID) {
        let value = PictureGroups.boundedName(name)
        guard !value.isEmpty else { return }
        model.changePictureGroup(id) { $0.name = value }
    }
    private func delete(_ groups: [PictureGroup]) { question = model.deleting(groups) }
}

extension AppModel {
    func deleting(_ groups: [PictureGroup], then: @escaping () -> Void = {}) -> Confirmation? {
        guard let first = groups.first else { return nil }
        let ids = Set(groups.map(\.id)), many = groups.count > 1, scope = ExplorerPresentationScope.current(self)
        return Confirmation(many ? "Delete " + Format.count(groups.count, "group") + "?" : "Delete “" + first.name + "”?", message: "The files themselves stay where they are.",
                            action: many ? "Delete Groups" : "Delete Group") { [self] in
            guard scope.permitsInteraction(in: self) else { return }
            savePictureGroups(pictureGroups.filter { !ids.contains($0.id) }); then()
        }
    }
    func replacing(_ group: PictureGroup) -> Confirmation {
        let scope = ExplorerPresentationScope.current(self)
        return Confirmation("Replace the pictures of “" + group.name + "”?", message: "It will hold the " + Format.count(stage.pictureCount, "picture") + " on screen instead.", action: "Replace Pictures") { [self] in
            guard scope.permitsInteraction(in: self) else { return }
            saveCurrentPictures(name: group.name, into: group.id)
        }
    }
}

/// Opening a group asks first; with pictures on screen, whether they close or the group joins them.
private struct OpenGroupDialog: ViewModifier {
    @EnvironmentObject private var model: AppModel
    @Binding var opening: PictureGroup?
    func body(content: Content) -> some View {
        content.confirmationDialog(title, isPresented: .present($opening), titleVisibility: .visible, presenting: opening) { group in
            choices(group)
        } message: { _ in
            if model.stage.pictureCount > 0 { Text(Format.count(model.stage.pictureCount, "picture") + " on screen now.") }
        }
    }
    private var title: String {
        guard let opening else { return "" }
        let count = Format.count(opening.members.count, "picture")
        return "Open “\(opening.name)” · \(count)"
    }
    @ViewBuilder private func choices(_ group: PictureGroup) -> some View {
        let screen = Format.count(model.stage.pictureCount, "Picture"), all = Format.count(group.members.count, "Picture")
        if model.stage.pictureCount > 0 {
            Button("Close the \(screen) on Screen and Open", role: .destructive) { model.openPictureGroup(group.id, replacing: true) }
            Button("Add to the Pictures on Screen") { model.openPictureGroup(group.id, replacing: false) }
        } else {
            Button("Open \(all)") { model.openPictureGroup(group.id, replacing: false) }
        }
        Button("Open on the Shelf") { model.openPictureGroup(group.id, replacing: false, shelf: true) }
    }
}

/// List offsets belong to the drawn rows, never to a newer array edited by a second window.
enum PictureGroupRowEdit {
    @discardableResult static func move<T: Identifiable>(_ rows: inout [T], shown: [T.ID], from offsets: IndexSet, to destination: Int) -> Bool {
        guard !offsets.isEmpty, (0...rows.count).contains(destination),
              offsets.allSatisfy(rows.indices.contains), rows.map(\.id) == shown else { return false }
        rows.move(fromOffsets: offsets, toOffset: destination)
        return true
    }
}

enum PictureGroupSummary {
    /// "4 pictures · 2 docked · 1 on the shelf · synced"
    static func line(_ group: PictureGroup) -> String {
        var parts = [Format.count(group.members.count, "picture")]
        let docked = group.members.filter { if case .docked = $0.placement { return !$0.minimized }; return false }.count
        let shelf = group.members.filter(\.minimized).count
        if docked > 0 { parts.append("\(docked) docked") }
        if shelf > 0 { parts.append("\(shelf) on the shelf") }
        if !group.synced.isEmpty { parts.append("synced") }
        return parts.joined(separator: " · ")
    }
    /// "1:05 · A–B 0:10–0:20 · 1.5× · repeat one · docked left"
    static func member(_ member: PictureGroupMember) -> String {
        var parts: [String] = []
        if member.kind != "image" {
            parts.append(PlayerTime.text(member.playback.seconds))
            if let loop = member.playback.loop, let end = loop.end { parts.append("A–B " + PlayerTime.text(loop.start) + "–" + PlayerTime.text(end)) }
            if member.playback.rate != 1 { parts.append(PlaybackSpeed.label(member.playback.rate)) }
            switch member.playback.repeatMode { case .one: parts.append("repeat one"); case .backAndForth: parts.append("back and forth"); case .all: parts.append("repeat all"); case .off: break }
            if member.playback.edits.muted { parts.append("muted") }
        }
        if member.minimized { parts.append("on the shelf") }
        switch member.placement {
        case .floating: if !member.minimized { parts.append("floating") }
        case let .docked(side): parts.append("docked " + ["leading": "left", "trailing": "right", "top": "top", "bottom": "bottom"][side.rawValue, default: side.rawValue])
        }
        return parts.joined(separator: " · ")
    }
}
