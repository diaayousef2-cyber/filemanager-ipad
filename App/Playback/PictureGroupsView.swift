import SwiftUI
import AVFoundation
import FileManagerCore

// MARK: - Covers

/// Group covers made from the members' files: a frame at a chosen time, kept in memory only.
@MainActor final class GroupCovers {
    static let shared = GroupCovers()
    private let cache = NSCache<NSString, UIImage>()
    /// Live covers playing now: past a few, covers stay still (decoders are shared with the pictures).
    fileprivate(set) var live = 0
    static let liveLimit = 4
    init() { cache.countLimit = 120 }
    func purge() { cache.removeAllObjects() }

    /// The frame of `entry` at `seconds` (videos), its picture (photos and GIFs), or nil (audio,
    /// and formats only VLC plays: the tile's own thumbnail shows instead).
    func frame(_ entry: ExplorerEntry, seconds: Double, model: AppModel) async -> UIImage? {
        let key = "\(entry.id)|\(entry.modified.timeIntervalSince1970)|\(Int(seconds * 10))" as NSString
        if let image = cache.object(forKey: key) { return image }
        guard entry.kind == .video || entry.kind == .image, let file = try? await model.open(entry) else { return nil }
        defer { if let reader = file.reader { reader.revoke(); Task { await model.vault.release(reader) } } }
        var image: UIImage?
        if entry.kind == .image {
            if let data = try? await BackgroundWork.run({ try file.data(limit: DeviceBudget.imageBytes) }) { image = await ThumbnailWorker.shared.image(data: data, dimension: 640) }
        } else {
            var loader: EncryptedAssetLoader?
            let asset: AVURLAsset
            if let url = file.url { asset = AVURLAsset(url: url) }
            else if let reader = file.reader { loader = EncryptedAssetLoader(reader: reader, name: entry.name); asset = loader!.asset }
            else { return nil }
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true; generator.maximumSize = CGSize(width: 640, height: 640)
            generator.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600); generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
            if let frame = try? await generator.image(at: CMTime(seconds: max(0, seconds), preferredTimescale: 600)).image { image = UIImage(cgImage: frame) }
            withExtendedLifetime(loader) {}
        }
        if let image { cache.setObject(image, forKey: key) }
        return image
    }
}

/// A group's picture: a mosaic of up to four of its files, one chosen frame, or one of them
/// playing silently.
struct PictureGroupCoverView: View {
    @EnvironmentObject private var model: AppModel
    let group: PictureGroup
    var corner: CGFloat = Design.Radius.control
    var body: some View {
        ZStack {
            Color.black
            switch group.cover {
            case .mosaic: mosaic
            case let .frame(memberID, seconds):
                if let member = group.members.first(where: { $0.id == memberID }) { MemberPicture(member: member, seconds: seconds) } else { mosaic }
            case let .live(memberID):
                if let member = group.members.first(where: { $0.id == memberID }) { LiveCover(member: member) } else { mosaic }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: corner, style: .continuous).strokeBorder(.white.opacity(0.08)))
        .accessibilityHidden(true)
    }
    @ViewBuilder private var mosaic: some View {
        let members = Array(group.members.prefix(4))
        GeometryReader { geometry in
            let columns = members.count > 1 ? 2 : 1, rows = members.count > 2 ? 2 : 1
            let width = (geometry.size.width - CGFloat(columns - 1)) / CGFloat(columns), height = (geometry.size.height - CGFloat(rows - 1)) / CGFloat(rows)
            ForEach(Array(members.enumerated()), id: \.element.id) { index, member in
                // Three pictures: the third spans the bottom row.
                let wide = members.count == 3 && index == 2
                MemberPicture(member: member, seconds: member.playback.seconds)
                    .frame(width: wide ? geometry.size.width : width, height: height).clipped()
                    .offset(x: wide ? 0 : CGFloat(index % columns) * (width + 1), y: CGFloat(index / columns) * (height + 1))
            }
        }
    }
}

/// One member's picture at a time: the chosen frame, else the file's own thumbnail, else its symbol.
private struct MemberPicture: View {
    @EnvironmentObject private var model: AppModel
    let member: PictureGroupMember
    let seconds: Double
    @State private var entry: ExplorerEntry?
    @State private var image: UIImage?
    var body: some View {
        ZStack {
            Design.color(FileKind(rawValue: member.kind) ?? .video).opacity(0.25)
            if let image { Image(uiImage: image).resizable().scaledToFill() }
            else if let entry { TileImage(entry: entry, style: TileStyle(session: model.presentationID), model: model, symbolSize: 18) }
            else { Image(systemName: (FileKind(rawValue: member.kind) ?? .video).symbol).font(.system(size: 16, weight: .semibold)).foregroundStyle(.white.opacity(0.8)) }
        }
        .task(id: "\(member.source.item?.uuidString ?? member.source.path ?? "")|\(Int(seconds * 10))") {
            var found = model.pictureGroupEntries[member.source]
            if found == nil { found = await model.pictureGroupEntry(member.source) }
            guard !Task.isCancelled else { return }
            entry = found
            if let found, let frame = await GroupCovers.shared.frame(found, seconds: seconds, model: model), !Task.isCancelled { image = frame }
        }
    }
}

/// A member playing silently from its saved place (its A–B loop when it has one), over and over.
private struct LiveCover: View {
    @EnvironmentObject private var model: AppModel
    let member: PictureGroupMember
    @StateObject private var runner = LiveCoverRunner()
    var body: some View {
        ZStack {
            MemberPicture(member: member, seconds: member.playback.seconds)
            if let player = runner.player { PlayerSurface(player: player, fill: true).transition(.opacity) }
        }
        .onAppear { runner.start(member, model: model) }
        .onDisappear { runner.stop() }
    }
}

@MainActor private final class LiveCoverRunner: ObservableObject {
    @Published private(set) var player: AVQueuePlayer?
    private var looper: AVPlayerLooper?
    private var loader: EncryptedAssetLoader?
    private var reader: CryptoReader?
    private weak var model: AppModel?
    private var task: Task<Void, Never>?
    private var counted = false
    func start(_ member: PictureGroupMember, model: AppModel) {
        guard task == nil, player == nil, member.kind == "video", GroupCovers.shared.live < GroupCovers.liveLimit else { return }
        self.model = model
        GroupCovers.shared.live += 1; counted = true
        task = Task { [weak self] in
            guard let entry = await model.pictureGroupEntry(member.source), let file = try? await model.open(entry) else { return }
            guard let self, !Task.isCancelled else { if let reader = file.reader { reader.revoke(); await model.vault.release(reader) }; return }
            let asset: AVURLAsset
            if let url = file.url { asset = AVURLAsset(url: url) }
            else if let reader = file.reader { let loader = EncryptedAssetLoader(reader: reader, name: entry.name); self.loader = loader; self.reader = reader; asset = loader.asset }
            else { return }
            guard (try? await asset.load(.isPlayable)) == true, let duration = try? await asset.load(.duration).seconds, duration.isFinite, duration > 0, !Task.isCancelled else { self.stop(); return }
            // Its loop, or a few seconds from where it was saved.
            let start = min(max(0, member.playback.loop?.start ?? member.playback.seconds), max(0, duration - 1))
            let end = min(duration, member.playback.loop?.end ?? start + 8)
            let item = AVPlayerItem(asset: asset)
            item.preferredForwardBufferDuration = 2
            let player = AVQueuePlayer()
            player.isMuted = true; player.preventsDisplaySleepDuringVideoPlayback = false
            self.looper = AVPlayerLooper(player: player, templateItem: item, timeRange: CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600), end: CMTime(seconds: max(start + 0.5, end), preferredTimescale: 600)))
            withAnimation(Design.Motion.resolved(Design.Motion.fade)) { self.player = player }
            player.play()
        }
    }
    func stop() {
        task?.cancel(); task = nil
        looper?.disableLooping(); looper = nil
        player?.pause(); player?.removeAllItems(); player = nil; loader = nil
        if let reader, let model { reader.revoke(); Task { await model.vault.release(reader) } }
        reader = nil
        if counted { GroupCovers.shared.live = max(0, GroupCovers.shared.live - 1); counted = false }
    }
}

// MARK: - Toolbar and panel

/// The toolbar button beside Playlists: the picture groups of the open library.
struct PictureGroupsToolbarButton: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        Button { model.pictureGroupsShown = true } label: { Image(systemName: "rectangle.on.rectangle.angled") }
            .accessibilityLabel("Picture groups").accessibilityIdentifier("pictureGroups.open")
            .popover(isPresented: $model.pictureGroupsShown, arrowEdge: .top) { PictureGroupsPanel().environmentObject(model) }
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
            .navigationTitle("Picture Groups").navigationBarTitleDisplayMode(.inline)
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
        Button { opening = group } label: {
            HStack(spacing: 14) {
                PictureGroupCoverView(group: group).frame(width: 96, height: 60)
                VStack(alignment: .leading, spacing: 3) {
                    Text(group.name).font(.headline).foregroundStyle(.primary).lineLimit(1)
                    Text(PictureGroupSummary.line(group)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: 0)
                Button { path.append(group.id) } label: { Image(systemName: "info.circle").font(.title3) }
                    .buttonStyle(.borderless).accessibilityLabel("Edit " + group.name)
            }
            .padding(.vertical, 4).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("pictureGroups.group." + group.name)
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
        let value = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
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
    private var group: PictureGroup? { model.pictureGroups.first { $0.id == id } }

    var body: some View {
        List {
            if let group {
                Section {
                    PictureGroupCoverView(group: group, corner: Design.Radius.tile).frame(height: 200).listRowInsets(EdgeInsets())
                    TextField("Name", text: $name).font(.headline)
                        .onSubmit { commitName() }
                        .accessibilityIdentifier("pictureGroup.name")
                    Button("Open…", systemImage: "play.rectangle.fill") { opening = group }
                }
                Section {
                    Picker("Cover", selection: Binding(get: { coverKind(group.cover) }, set: { setCover($0, group: group) })) {
                        Text("Mosaic").tag(0); Text("Frame").tag(1)
                        if group.members.contains(where: { $0.kind == "video" }) { Text("Live").tag(2) }
                    }.pickerStyle(.segmented)
                    if case .mosaic = group.cover {} else {
                        Picker("Picture", selection: Binding(get: { group.cover.member ?? group.members[0].id }, set: { member in setCoverMember(member, group: group) })) {
                            ForEach(group.members.filter { group.cover.isLive ? $0.kind == "video" : true }) { Text($0.name).tag($0.id) }
                        }
                    }
                    if case let .frame(memberID, _) = group.cover, let member = group.members.first(where: { $0.id == memberID }), member.kind == "video" {
                        Button("Choose the Frame…", systemImage: "film") { choosingFrame = member }
                    }
                } header: { Text("Cover") } footer: { Text("Mosaic shows up to four pictures; Frame, one moment of a picture; Live plays one silently while this list is open.") }
                Section {
                    ForEach(group.members) { member in
                        HStack(spacing: 12) {
                            MemberThumb(member: member).frame(width: 56, height: 36)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(member.name).font(.subheadline.weight(.medium)).lineLimit(1)
                                Text(PictureGroupSummary.member(member)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }
                        .swipeActions { Button("Remove", systemImage: "minus.circle", role: .destructive) { remove(member.id, from: group) } }
                        .contextMenu { Button("Remove from Group", systemImage: "minus.circle", role: .destructive) { remove(member.id, from: group) } }
                    }
                    .onMove { from, to in model.changePictureGroup(id) { $0.members.move(fromOffsets: from, toOffset: to) } }
                    .onDelete { offsets in let ids = offsets.map { group.members[$0].id }; for member in ids { remove(member, from: group) } }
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
        .navigationTitle(group?.name ?? "Group").navigationBarTitleDisplayMode(.inline)
        .toolbar { EditButton() }
        .onAppear { name = group?.name ?? "" }
        .onDisappear { commitName() }
        .sheet(item: $choosingFrame) { member in CoverFramePicker(groupID: id, member: member).environmentObject(model) }
    }

    private func commitName() {
        let value = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
        guard !value.isEmpty, value != group?.name else { return }
        model.changePictureGroup(id) { $0.name = value }
    }
    private func remove(_ member: UUID, from group: PictureGroup) {
        guard let kept = PictureGroups.pruned(group, keeping: Set(group.members.map(\.id)).subtracting([member])) else {
            model.savePictureGroups(model.pictureGroups.filter { $0.id != id }); dismiss(); return
        }
        model.changePictureGroup(id) { $0 = kept }
    }
    private func coverKind(_ cover: PictureGroupCover) -> Int {
        switch cover { case .mosaic: return 0; case .frame: return 1; case .live: return 2 }
    }
    private func setCover(_ kind: Int, group: PictureGroup) {
        let first = group.cover.member.flatMap { id in group.members.first { $0.id == id } } ?? group.members.first { $0.kind == "video" } ?? group.members[0]
        model.changePictureGroup(id) { value in
            switch kind {
            case 1: value.cover = .frame(member: first.id, seconds: first.playback.seconds)
            case 2: value.cover = first.kind == "video" ? .live(member: first.id) : .mosaic
            default: value.cover = .mosaic
            }
        }
    }
    private func setCoverMember(_ member: UUID, group: PictureGroup) {
        guard let found = group.members.first(where: { $0.id == member }) else { return }
        model.changePictureGroup(id) { value in
            if case .live = value.cover { value.cover = .live(member: member) } else { value.cover = .frame(member: member, seconds: found.playback.seconds) }
        }
    }
}

private extension PictureGroupCover {
    var isLive: Bool { if case .live = self { return true }; return false }
}

private struct MemberThumb: View {
    let member: PictureGroupMember
    var body: some View {
        MemberPicture(member: member, seconds: member.playback.seconds)
            .clipShape(RoundedRectangle(cornerRadius: Design.Radius.small, style: .continuous))
    }
}

/// Picks the cover frame of a video member: a scrubber over its length with the frame above.
private struct CoverFramePicker: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let groupID: UUID
    let member: PictureGroupMember
    @State private var seconds = 0.0
    @State private var duration = 0.0
    @State private var image: UIImage?
    @State private var entry: ExplorerEntry?
    var body: some View {
        NavigationStack {
            VStack(spacing: Design.Space.l) {
                ZStack {
                    Color.black
                    if let image { Image(uiImage: image).resizable().scaledToFit() } else { ProgressView().tint(.white) }
                }
                .frame(maxWidth: .infinity).aspectRatio(16 / 9, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: Design.Radius.tile, style: .continuous))
                HStack {
                    Text(PlayerTime.text(seconds)).monospacedDigit()
                    Slider(value: $seconds, in: 0...max(0.1, duration)).disabled(duration <= 0)
                    Text(PlayerTime.text(duration)).monospacedDigit().foregroundStyle(.secondary)
                }
                .font(.subheadline)
                Spacer(minLength: 0)
            }
            .padding()
            .navigationTitle(member.name).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Use Frame") { model.changePictureGroup(groupID) { $0.cover = .frame(member: member.id, seconds: seconds) }; dismiss() }
                }
            }
            .task {
                seconds = member.playback.seconds
                guard let found = await model.pictureGroupEntry(member.source) else { return }
                entry = found
                duration = await DurationStore.shared.duration(for: found, model: model) ?? 0
                if duration > 0 { seconds = min(seconds, duration) }
            }
            .task(id: Int(seconds * 4)) {
                guard let entry else { return }
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled else { return }
                if let frame = await GroupCovers.shared.frame(entry, seconds: seconds, model: model), !Task.isCancelled { image = frame }
            }
        }
        .frame(minWidth: 520, minHeight: 460)
    }
}
