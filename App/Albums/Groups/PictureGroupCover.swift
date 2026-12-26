import SwiftUI
import FileManagerCore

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
        .clipShape(RoundedRectangle.rounded(corner))
        .overlay(RoundedRectangle.rounded(corner).strokeBorder(.white.opacity(0.08)))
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

struct MemberPicture: View {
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
                    .font(.callout.weight(.semibold)).foregroundStyle(.white.opacity(0.8))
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
