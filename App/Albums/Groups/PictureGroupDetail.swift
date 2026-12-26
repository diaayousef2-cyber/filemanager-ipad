import SwiftUI
import FileManagerCore

/// One group: its name, cover, pictures (reorder, remove) and actions.
struct PictureGroupDetailView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let id: UUID
    @Binding var opening: PictureGroup?
    @State private var name = ""
    @State private var observedName = ""
    @State private var framing: PictureGroupMember?
    @State private var chosen: UUID?
    @State private var question: Confirmation?
    private var group: PictureGroup? { model.pictureGroups.first { $0.id == id } }

    var body: some View {
        Group {
            if let group { form(group) } else { EmptyState("Group Deleted", symbol: "rectangle.on.rectangle.slash") }
        }
        .appNavigationTitle(group?.name ?? "Group") { ToolbarItem(placement: .topBarTrailing) { if (group?.members.count ?? 0) > 1 { EditButton() } } }
        .navigationBarTitleDisplayMode(.inline)
        .confirmation($question)
        .onAppear { name = group?.name ?? ""; observedName = name; chosen = group?.cover.member }
        .onChange(of: group?.name) { _, update in
            if name == observedName { name = update ?? ""; observedName = name }
        }
        .onDisappear { commitName() }
        .sheet(item: $framing) { member in GroupCoverEditor(groupID: id, member: member) }
    }

    private func form(_ group: PictureGroup) -> some View {
        CardList {
            Section {
                // The saved cover is a square, exactly as framed in the editor.
                // A mosaic has no chosen crop and can use the full banner.
                PictureGroupCoverView(group: group, corner: Design.Radius.tile)
                    .frame(width: group.cover.member == nil ? nil : 200, height: 200)
                    .frame(maxWidth: .infinity, alignment: .center).listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
            }
            Section {
                TextField("Name", text: $name).font(.headline).onSubmit { commitName() }.accessibilityIdentifier("pictureGroup.name")
                Button { opening = group } label: { RowLabel("Open…", symbol: "play.rectangle.fill") }
            }
            Section {
                Button { chosen = nil; model.changePictureGroup(id) { $0.cover = .mosaic } } label: { RowLabel("Use Mosaic", symbol: "square.grid.2x2", filled: false) }
                Button {
                    framing = group.members.first { $0.id == chosen && $0.kind != "audio" } ?? group.members.first { $0.kind != "audio" }
                } label: { RowLabel("Edit Cover…", symbol: "crop", filled: false) }
                .disabled(!group.members.contains { $0.kind != "audio" })
            } header: { Text("Cover") } footer: { Text("Choose a photo or video below, then its frame, live stretch and square here.") }
            Section {
                ForEach(group.members) { member in row(member, in: group) }
                    .onMove { from, to in
                    model.changePictureGroup(id) { latest in
                        _ = PictureGroupRowEdit.move(&latest.members, shown: group.members.map(\.id), from: from, to: to)
                    }
                }
                    .onDelete { offsets in remove(Set(offsets.compactMap { group.members.indices.contains($0) ? group.members[$0].id : nil })) }
            } header: { Text(Format.count(group.members.count, "picture")) } footer: {
                Text("From back to front: pictures later in the list open in front, and docked ones take their side in this order. Removing the last picture deletes the group.")
            }
            Section {
                if model.stage.pictureCount > 0 {
                    Button { question = model.replacing(group) } label: { RowLabel("Replace with the Pictures on Screen…", symbol: "arrow.triangle.2.circlepath", filled: false) }
                }
                Button { model.duplicatePictureGroup(group.id) } label: { RowLabel("Duplicate", symbol: "plus.square.on.square", filled: false) }
                Button { question = model.deleting([group]) { dismiss() } } label: { RowLabel("Delete Group…", symbol: "trash", filled: false, destructive: true) }
            }
        }
    }
    private func row(_ member: PictureGroupMember, in group: PictureGroup) -> some View {
        Button { if member.kind != "audio" { Haptics.select(); chosen = member.id } } label: {
            HStack(spacing: Design.Space.m) {
                MemberPicture(groupID: group.id, member: member).frame(width: 72, height: 48).clipShape(.rounded(Design.Radius.control))
                VStack(alignment: .leading, spacing: Design.Space.xxs) {
                    Text(member.name).font(.subheadline.weight(.medium)).foregroundStyle(.primary).lineLimit(1)
                    Text(PictureGroupSummary.member(member)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: 0)
                if member.id == chosen { Image(systemName: "checkmark.circle.fill").foregroundStyle(Design.accent).accessibilityLabel("Chosen for the cover") }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .swipeActions { SwipeRemove("Remove", symbol: "minus.circle") { remove([member.id]) } }
        .contextMenu { Button("Remove from Group", systemImage: "minus.circle", role: .destructive) { remove([member.id]) } }
    }

    private func commitName() {
        let value = PictureGroups.boundedName(name)
        guard !value.isEmpty, value != observedName, let group else { return }
        guard group.name == observedName else {
            name = group.name; observedName = group.name
            model.showToast("The group was renamed in another window. The newer name was kept.", symbol: "info.circle")
            return
        }
        model.changePictureGroup(id) { $0.name = value }
        observedName = value; name = value
    }
    private func remove(_ members: Set<UUID>) {
        guard !members.isEmpty else { return }
        if let chosen, members.contains(chosen) { self.chosen = nil }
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
    @State private var originalCover: PictureGroupCover?
    @State private var origin: FileInteractionSession?
    var body: some View {
        if let entry { ThumbnailEditor(entry: entry, onSave: save) } else {
            PanelSheet("Picture", size: .page, close: .cancel) {
                if failed { FailureState("Picture Unavailable", message: "The file can’t be found right now. The group keeps it.") } else { LoadingState() }
            }
            .task {
                let session = model.fileInteractionSession
                guard var found = await model.pictureGroupEntry(member.source) else { if !Task.isCancelled { failed = true }; return }
                guard !Task.isCancelled, session == model.fileInteractionSession else { return }
                guard let group = model.pictureGroups.first(where: { $0.id == groupID }), group.members.contains(where: { $0.id == member.id && $0.source == member.source }) else { failed = true; return }
                found.thumbnail = group.cover.presentation(for: member)
                originalCover = group.cover; origin = session; entry = found
            }
        }
    }
    private func save(_ choice: ThumbnailChoice?) {
        guard origin == model.fileInteractionSession, let originalCover else { return }
        model.changePictureGroup(groupID) { group in
            guard group.cover == originalCover else { model.notice = "The cover changed in another window. The newer cover was kept."; return }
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
