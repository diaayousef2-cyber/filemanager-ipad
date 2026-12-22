import SwiftUI
import AVFoundation
import FileManagerCore

// MARK: - Covers

/// The same stable cache slot is used by saved group rows and their shelf icons.
extension ExplorerEntry {
    func savedGroupIcon(group: UUID, member: PictureGroupMember) -> ExplorerEntry {
        savedGroupIcon(group: group, memberID: member.id, at: member.playback.seconds, photoArtwork: member.photoArtwork)
    }
    func savedGroupIcon(group: UUID, memberID: UUID, at seconds: Double, photoArtwork: Data? = nil) -> ExplorerEntry {
        var entry = self
        entry.thumbnailIdentity = "group-member-\(group.uuidString)-\(memberID.uuidString)"
        if kind == .video {
            entry.thumbnail = ThumbnailChoice(mode: .still, revision: memberID, start: seconds.isFinite ? max(0, seconds) : 0)
        } else if kind == .image, let photoArtwork {
            entry.thumbnail = photoArtwork.isEmpty ? nil : ThumbnailChoice(encoded: photoArtwork)
        }
        return entry
    }
}

extension PictureGroupCover {
    /// A group tile and its editor must resolve the very same presentation,
    /// including the live segment saved by an earlier group.
    func presentation(for member: PictureGroupMember) -> ThumbnailChoice? {
        guard self.member == member.id else {
            return member.kind == "video" ? ThumbnailChoice(mode: .still, revision: member.id, start: member.playback.seconds) : nil
        }
        switch self {
        case let .custom(_, data): return data.flatMap(ThumbnailChoice.init(encoded:))
        case let .frame(_, seconds): return ThumbnailChoice(mode: .still, revision: member.id, start: seconds)
        case .live:
            let start = max(0, member.playback.loop?.start ?? member.playback.seconds)
            let end = max(start + LiveFramePlan.minimumLength, member.playback.loop?.end ?? start + 4)
            return ThumbnailChoice(mode: .live, revision: member.id, start: start, end: end, frames: 20)
        case .mosaic: return nil
        }
    }
}

/// A group's picture uses the ordinary thumbnail renderer and its clipping-aware
/// animation clock, rather than an extra continuously running AVPlayer.
struct PictureGroupCoverView: View {
    @EnvironmentObject private var model: AppModel
    private struct SourceKey: Equatable {
        var refs: [PlaylistReference]; var session: UUID; var files: UUID
    }
    @State private var loadedKey: SourceKey?
    @State private var loadedSources: [PlaylistReference: ExplorerEntry] = [:]
    private var key: SourceKey {
        let refs: [PlaylistReference]
        if let id = group.cover.member, let member = group.members.first(where: { $0.id == id }) { refs = [member.source] }
        else { refs = Array(group.members.prefix(4).map(\.source)) }
        return SourceKey(refs: refs, session: model.presentationID, files: model.albumFilesystemRevision)
    }
    private var sources: [PlaylistReference: ExplorerEntry] { loadedKey == key ? loadedSources : [:] }
    let group: PictureGroup
    var corner: CGFloat = Design.Radius.control
    var body: some View {
        ZStack {
            Color.black
            if let id = group.cover.member, let member = group.members.first(where: { $0.id == id }) {
                MemberPicture(groupID: group.id, member: member, custom: true, choice: group.cover.presentation(for: member), side: 192, batch: sources)
            } else { mosaic }
        }
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: corner, style: .continuous).strokeBorder(.white.opacity(0.08)))
        .accessibilityHidden(true)
        .task(id: key) {
            let request = key
            let result = (try? await model.resolveGroupReferences(request.refs)) ?? [:]
            guard !Task.isCancelled, key == request else { return }
            loadedSources = result; loadedKey = request
        }
    }
    private var mosaic: some View {
        let members = Array(group.members.prefix(4))
        return GeometryReader { geometry in
            let columns = members.count > 1 ? 2 : 1, rows = members.count > 2 ? 2 : 1
            let width = (geometry.size.width - CGFloat(columns - 1)) / CGFloat(columns)
            let height = (geometry.size.height - CGFloat(rows - 1)) / CGFloat(rows)
            ForEach(Array(members.enumerated()), id: \.element.id) { index, member in
                let wide = members.count == 3 && index == 2
                MemberPicture(groupID: group.id, member: member, batch: sources)
                    .frame(width: wide ? geometry.size.width : width, height: height).clipped()
                    .offset(x: wide ? 0 : CGFloat(index % columns) * (width + 1), y: CGFloat(index / columns) * (height + 1))
            }
        }
    }
}

private struct MemberPicture: View {
    @EnvironmentObject private var model: AppModel
    let groupID: UUID
    let member: PictureGroupMember
    var custom = false
    var choice: ThumbnailChoice? = nil
    var side: CGFloat = 64
    var batch: [PlaylistReference: ExplorerEntry]? = nil
    @State private var resolved: ExplorerEntry?
    private struct Key: Equatable {
        let source: PlaylistReference
        let session: UUID
        let revision: UUID
    }
    private var key: Key { Key(source: member.source, session: model.presentationID, revision: model.albumFilesystemRevision) }
    @State private var loaded: Key?
    var body: some View {
        ZStack {
            Design.color(FileKind(rawValue: member.kind) ?? .video).opacity(0.25)
            if let resolved = batch.map({ $0[member.source] }) ?? (loaded == key ? resolved : nil) {
                let visual = presentation(resolved)
                TileImage(entry: visual, style: TileStyle(obscured: model.obscured, session: model.presentationID,
                    pictureSide: side, allowLiveThumbnails: custom), model: model, symbolSize: 18)
            } else {
                Image(systemName: (FileKind(rawValue: member.kind) ?? .video).symbol)
                    .font(.system(size: 16, weight: .semibold)).foregroundStyle(.white.opacity(0.8))
            }
        }
        .task(id: key) {
            guard batch == nil else { return }
            let requested = key
            let entry = await model.pictureGroupEntry(member.source)
            guard !Task.isCancelled, requested == key else { return }
            resolved = entry; loaded = requested
        }
    }
    private func presentation(_ source: ExplorerEntry) -> ExplorerEntry {
        if custom {
            var entry = source
            entry.thumbnailIdentity = "group-cover-" + groupID.uuidString
            entry.thumbnail = choice
            return entry
        }
        return source.savedGroupIcon(group: groupID, member: member)
    }
}

// MARK: - Toolbar and panel

/// The toolbar button beside Playlists: the picture groups of the open library.
struct PictureGroupsToolbarButton: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        Button { model.pictureGroupsShown = true } label: { Image(systemName: "rectangle.on.rectangle.angled") }
            .accessibilityLabel("Picture groups").accessibilityIdentifier("pictureGroups.open")
            .sheet(isPresented: $model.pictureGroupsShown) {
                PictureGroupsPanel().environmentObject(model).presentationDetents([.large]).presentationDragIndicator(.visible)
            }
    }
}

/// Saved picture groups: save the pictures on screen, open a group (in place of the pictures on
/// screen or beside them), and rename, reorder, edit, duplicate or delete groups.
struct PictureGroupsPanel: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var naming = false
    @State private var name = ""
    @State private var opening: PictureGroup?
    @State private var renaming: PictureGroup?
    @State private var updating: PictureGroup?
    @State private var deleting: PictureGroup?
    @State private var query = ""
    @State private var path: [UUID] = []

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    Button { name = PictureGroups.suggestedName(model.pictureGroups); naming = true } label: {
                        Label(onScreen == 0 ? "Save Pictures as a Group" : "Save \(AppModel.count(onScreen, "Picture")) as a Group", systemImage: "plus.rectangle.on.rectangle")
                    }
                    .disabled(onScreen == 0 || model.pictureGroupsState != .loaded)
                    .accessibilityIdentifier("pictureGroups.save")
                } footer: {
                    Text(onScreen == 0 ? "Open some pictures, then save them here to play them together later." :
                            "Saves where each picture is, its size, place in a dock or on the shelf, and how it plays: position, speed, repeat, A–B loop, sound and look.")
                }
                if model.pictureGroupsState == .loading { HStack { Spacer(); ProgressView(); Spacer() } }
                Section {
                    ForEach(filtered) { group in row(group) }
                        .onMove { from, to in
                            guard query.isEmpty else { return }
                            var next = model.pictureGroups; next.move(fromOffsets: from, toOffset: to); model.savePictureGroups(next)
                        }
                        .onDelete { offsets in
                            let ids = Set(offsets.map { filtered[$0].id })
                            model.savePictureGroups(model.pictureGroups.filter { !ids.contains($0.id) })
                        }
                } header: { if !model.pictureGroups.isEmpty { Text("\(model.pictureGroups.count) groups") } }
                if model.pictureGroupsState == .loaded, model.pictureGroups.isEmpty {
                    ContentUnavailableView("No Picture Groups", systemImage: "rectangle.on.rectangle.angled", description: Text("Saved groups open their pictures where they were, playing as they were."))
                }
            }
            .appNavigationTitle("Picture Groups").navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Find a group")
            .navigationDestination(for: UUID.self) { id in PictureGroupDetailView(id: id, opening: $opening) }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) { if !model.pictureGroups.isEmpty { EditButton() } }
            }
            .alert("Save as a Group", isPresented: $naming) {
                TextField("Name", text: $name).accessibilityIdentifier("pictureGroups.name")
                Button("Save") { model.saveCurrentPictures(name: name) }
                Button("Cancel", role: .cancel) {}
            } message: { Text(AppModel.count(onScreen, "picture") + " on screen and on the shelf.") }
            .alert("Rename Group", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Name", text: $name)
                Button("Rename") { if let id = renaming?.id { rename(id) } }
                Button("Cancel", role: .cancel) {}
            }
            .confirmationDialog(updating.map { "Replace the pictures of “\($0.name)” with the \(AppModel.count(onScreen, "picture")) on screen?" } ?? "",
                                isPresented: Binding(get: { updating != nil }, set: { if !$0 { updating = nil } }), titleVisibility: .visible) {
                Button("Replace Pictures") { if let updating { model.saveCurrentPictures(name: updating.name, into: updating.id) } }
            }
            .confirmationDialog(deleting.map { "Delete “\($0.name)”?" } ?? "", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
                Button("Delete Group", role: .destructive) { if let id = deleting?.id { model.savePictureGroups(model.pictureGroups.filter { $0.id != id }) } }
            } message: { Text("The files themselves stay where they are.") }
            .modifier(OpenGroupDialog(opening: $opening))
        }
        .frame(minWidth: 420, idealWidth: 460, minHeight: 520, idealHeight: 640)
        .presentationCompactAdaptation(.popover)
        .task { await model.loadPictureGroups() }
    }

    private var onScreen: Int { model.stage.pictureCount }
    private var filtered: [PictureGroup] { query.isEmpty ? model.pictureGroups : model.pictureGroups.filter { $0.name.localizedStandardContains(query) } }

    private func row(_ group: PictureGroup) -> some View {
        HStack(spacing: 12) {
            Button { opening = group } label: {
                HStack(spacing: 14) {
                    PictureGroupCoverView(group: group).frame(width: group.cover.member == nil ? 96 : 60, height: 60)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(group.name).font(.headline).foregroundStyle(.primary).lineLimit(1)
                        Text(PictureGroupSummary.line(group)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityIdentifier("pictureGroups.group." + group.name)
            Button { path.append(group.id) } label: {
                Image(systemName: "info.circle").font(.title3).frame(width: 44, height: 44)
            }.buttonStyle(.borderless).accessibilityLabel("Edit " + group.name)
        }
        .padding(.vertical, 4)
        .contextMenu {
            Button("Open…", systemImage: "play.rectangle") { opening = group }
            if onScreen > 0 { Button("Add to the Pictures on Screen", systemImage: "plus.rectangle.on.rectangle") { model.openPictureGroup(group.id, replacing: false) } }
            Button("Open on the Shelf", systemImage: "rectangle.stack") { model.openPictureGroup(group.id, replacing: false, shelf: true) }
            Divider()
            Button("Rename", systemImage: "pencil") { name = group.name; renaming = group }
            Button("Edit Group…", systemImage: "slider.horizontal.3") { path.append(group.id) }
            if onScreen > 0 { Button("Replace with the Pictures on Screen", systemImage: "arrow.triangle.2.circlepath") { updating = group } }
            Button("Duplicate", systemImage: "plus.square.on.square") { model.duplicatePictureGroup(group.id) }
            Divider()
            Button("Delete", systemImage: "trash", role: .destructive) { deleting = group }
        }
        .swipeActions(edge: .leading) { Button("Rename", systemImage: "pencil") { name = group.name; renaming = group }.tint(.indigo) }
    }

    private func rename(_ id: UUID) {
        let value = PictureGroups.boundedName(name)
        guard !value.isEmpty else { return }
        model.changePictureGroup(id) { $0.name = value }
    }
}

/// Opening a group asks first; with pictures on screen, whether they close or the group joins them.
private struct OpenGroupDialog: ViewModifier {
    @EnvironmentObject private var model: AppModel
    @Binding var opening: PictureGroup?
    func body(content: Content) -> some View {
        let onScreen = model.stage.pictureCount
        content.confirmationDialog(opening.map { "Open “\($0.name)” · \(AppModel.count($0.members.count, "picture"))" } ?? "",
                                   isPresented: Binding(get: { opening != nil }, set: { if !$0 { opening = nil } }), titleVisibility: .visible) {
            if let group = opening {
                if onScreen > 0 {
                    Button("Close the \(AppModel.count(onScreen, "Picture")) on Screen and Open", role: .destructive) { model.openPictureGroup(group.id, replacing: true) }
                    Button("Add to the Pictures on Screen") { model.openPictureGroup(group.id, replacing: false) }
                } else {
                    Button("Open \(AppModel.count(group.members.count, "Picture"))") { model.openPictureGroup(group.id, replacing: false) }
                }
                Button("Open on the Shelf") { model.openPictureGroup(group.id, replacing: false, shelf: true) }
            }
        } message: {
            if onScreen > 0 { Text("\(AppModel.count(onScreen, "picture")) on screen now.") }
        }
    }
}

enum PictureGroupSummary {
    /// "4 pictures · 2 docked · 1 on the shelf · synced"
    static func line(_ group: PictureGroup) -> String {
        var parts = [AppModel.count(group.members.count, "picture")]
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
            if member.playback.rate != 1 { parts.append(member.playback.rate.formatted(.number.precision(.fractionLength(0...2))) + "×") }
            switch member.playback.repeatMode { case .one: parts.append("repeat one"); case .all: parts.append("repeat all"); case .off: break }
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

// MARK: - Detail

/// One group: its name, cover, pictures (reorder, remove) and actions.
struct PictureGroupDetailView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let id: UUID
    @Binding var opening: PictureGroup?
    @State private var name = ""
    @State private var choosingFrame: PictureGroupMember?
    @State private var selectedMember: UUID?
    private var group: PictureGroup? { model.pictureGroups.first { $0.id == id } }

    var body: some View {
        List {
            if let group {
                Section {
                    // The saved cover is a square, exactly as framed in the editor.
                    // A mosaic has no chosen crop and can use the full banner.
                    PictureGroupCoverView(group: group, corner: Design.Radius.tile)
                        .frame(width: group.cover.member == nil ? nil : 200, height: 200)
                        .frame(maxWidth: .infinity, alignment: .center).listRowInsets(EdgeInsets())
                    TextField("Name", text: $name).font(.headline)
                        .onSubmit { commitName() }
                        .accessibilityIdentifier("pictureGroup.name")
                    Button("Open…", systemImage: "play.rectangle.fill") { opening = group }
                }
                Section {
                    Button("Use Mosaic", systemImage: "square.grid.2x2") {
                        selectedMember = nil
                        model.changePictureGroup(id) { $0.cover = .mosaic }
                    }
                    Button("Edit Cover…", systemImage: "crop") {
                        choosingFrame = group.members.first { $0.id == selectedMember && $0.kind != "audio" }
                            ?? group.members.first { $0.kind != "audio" }
                    }.disabled(!group.members.contains { $0.kind != "audio" })
                } header: { Text("Cover") } footer: { Text("Select a photo or video below, then edit its crop, still frame or live segment here.") }
                Section {
                    ForEach(group.members) { member in
                        Button {
                            guard member.kind != "audio" else { return }
                            selectedMember = member.id
                        } label: {
                            HStack(spacing: 12) {
                                MemberPicture(groupID: group.id, member: member).frame(width: 72, height: 48)
                                    .clipShape(RoundedRectangle(cornerRadius: Design.Radius.control))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(member.name).font(.subheadline.weight(.medium)).lineLimit(1)
                                    Text(PictureGroupSummary.member(member)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                }
                                Spacer()
                                if member.id == selectedMember { Image(systemName: "checkmark.circle.fill").foregroundStyle(Design.accent) }
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        .swipeActions { Button("Remove", systemImage: "minus.circle", role: .destructive) { remove([member.id]) } }
                        .contextMenu { Button("Remove from Group", systemImage: "minus.circle", role: .destructive) { remove([member.id]) } }
                    }
                    .onMove { from, to in model.changePictureGroup(id) { $0.members.move(fromOffsets: from, toOffset: to) } }
                    .onDelete { offsets in remove(Set(offsets.compactMap { group.members.indices.contains($0) ? group.members[$0].id : nil })) }
                } header: { Text(AppModel.count(group.members.count, "picture")) } footer: {
                    Text("Back to front: pictures later in the list open in front, and docked pictures take their side in this order. Removing the last picture deletes the group.")
                }
                Section {
                    if model.stage.pictureCount > 0 {
                        Button("Replace with the \(AppModel.count(model.stage.pictureCount, "Picture")) on Screen", systemImage: "arrow.triangle.2.circlepath") {
                            model.saveCurrentPictures(name: group.name, into: group.id)
                        }
                    }
                    Button("Duplicate", systemImage: "plus.square.on.square") { model.duplicatePictureGroup(group.id) }
                    Button("Delete Group", systemImage: "trash", role: .destructive) { model.savePictureGroups(model.pictureGroups.filter { $0.id != id }); dismiss() }
                }
            } else {
                ContentUnavailableView("Group Deleted", systemImage: "rectangle.on.rectangle.slash")
            }
        }
        .sensoryFeedback(.selection, trigger: selectedMember)
        .appNavigationTitle(group?.name ?? "Group").navigationBarTitleDisplayMode(.inline)
        .toolbar { EditButton() }
        .onAppear { name = group?.name ?? ""; selectedMember = group?.cover.member }
        .onDisappear { commitName() }
        .sheet(item: $choosingFrame) { member in GroupCoverEditor(groupID: id, member: member).environmentObject(model) }
    }

    private func commitName() {
        let value = PictureGroups.boundedName(name)
        guard !value.isEmpty, value != group?.name else { return }
        model.changePictureGroup(id) { $0.name = value }
    }
    private func remove(_ members: Set<UUID>) {
        guard !members.isEmpty else { return }
        if let selectedMember, members.contains(selectedMember) { self.selectedMember = nil }
        model.removePictureGroupMembers(members, from: id)
        if group == nil { dismiss() }
    }
}

/// A saved group's cover edits are independent from the media's own thumbnail.
private struct GroupCoverEditor: View {
    @EnvironmentObject private var model: AppModel
    let groupID: UUID
    let member: PictureGroupMember
    @State private var entry: ExplorerEntry?
    @State private var failed = false
    var body: some View {
        Group {
            if let entry {
                if entry.kind == .video { ThumbnailEditor(entry: entry, onSave: save) }
                else { ImageThumbnailEditor(entry: entry, save: save) }
            } else if failed { ContentUnavailableView("Media unavailable", systemImage: "exclamationmark.triangle") }
            else { ProgressView("Opening media") }
        }
        .task {
            guard var found = await model.pictureGroupEntry(member.source), !Task.isCancelled else { failed = true; return }
            guard let group = model.pictureGroups.first(where: { $0.id == groupID }),
                  group.members.contains(where: { $0.id == member.id && $0.source == member.source }) else { failed = true; return }
            found.thumbnail = group.cover.presentation(for: member)
            entry = found
        }
    }
    private func save(_ choice: ThumbnailChoice?) {
        model.changePictureGroup(groupID) { group in
            guard let current = group.members.first(where: { $0.id == member.id && $0.source == member.source }) else { return }
            if group.cover.member == current.id {
                let previous = group.cover.presentation(for: current)
                if previous == nil && choice == nil { return }
                if let previous, let choice, previous.samePresentation(as: choice) { return }
            }
            group.cover = .custom(member: member.id, thumbnailData: choice?.encoded())
        }
    }
}
