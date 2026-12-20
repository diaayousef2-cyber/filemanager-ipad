import SwiftUI
import FileManagerCore

/// "Continue Watching" at the top of each library: long videos and audio left part of the way, most
/// recent first, with how far along each one is. Tapping resumes where it stopped. Items are
/// looked up by their own key (path or private identifier), so a file shows wherever it lives
/// and a trashed or missing file never shows.
struct ContinueWatchingRow: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var resume = ResumeCenter.shared
    @State private var items: [(entry: ExplorerEntry, point: ResumePoint)] = []
    var body: some View {
        Group {
            if !items.isEmpty { row }
            else { Color.clear.frame(height: 1) }
        }
        .task(id: TaskKey(revision: resume.revision, session: model.presentationID, inVault: model.inVault)) { await resolve() }
    }
    private struct TaskKey: Equatable { let revision: Int; let session: UUID; let inVault: Bool }

    private var row: some View {
        let side = max(150, model.tileSize)
        let style = TileStyle(tileSize: side, session: model.presentationID, pictureSide: side)
        return VStack(alignment: .leading, spacing: Design.Space.m) {
            Label("Continue Watching", systemImage: "clock.arrow.circlepath").font(.headline)
            // A plain stack (twelve cards at most): its height never depends on which cards are loaded,
            // so the self-sizing header around it settles at once whatever the width.
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: Design.Space.l) {
                    ForEach(items, id: \.entry.id) { item in
                        Button { resume.resumeNext(item.entry); model.navigate(item.entry) } label: { card(item.entry, item.point, style: style) }
                            .buttonStyle(.plain).hoverEffect(.lift)
                            .contextMenu {
                                Button("Start from the Beginning", systemImage: "backward.end") { resume.forget(item.entry); model.navigate(item.entry) }
                                Button("Show in Enclosing Folder", systemImage: "folder") { model.reveal(item.entry) }
                                Button("Remove from Continue Watching", systemImage: "xmark") { resume.forget(item.entry) }
                            }
                            .accessibilityLabel(item.entry.name).accessibilityValue("\(Int(item.point.position / max(1, item.point.duration) * 100)) percent watched")
                            .accessibilityIdentifier("continue." + item.entry.name)
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .padding(.horizontal, Design.Space.l).padding(.top, Design.Space.m).padding(.bottom, Design.Space.s)
    }

    private func card(_ entry: ExplorerEntry, _ point: ResumePoint, style: TileStyle) -> some View {
        let fraction = min(1, max(0.02, point.position / max(1, point.duration)))
        return VStack(alignment: .leading, spacing: 6) {
            TileImage(entry: entry, style: style, model: model)
                .frame(width: style.pictureSide, height: style.pictureSide)
                .clipShape(RoundedRectangle(cornerRadius: Design.Radius.tile, style: .continuous))
                .overlay(alignment: .bottom) { ProgressView(value: fraction).tint(Design.accent).padding(8) }
            Text(entry.name).font(.subheadline.weight(.medium)).lineLimit(1)
            Text(PlayerTime.text(max(0, point.duration - point.position)) + " left").font(.caption).foregroundStyle(.secondary)
        }
        .frame(width: style.pictureSide)
    }

    /// Up to 12 entries for the newest positions that still exist in the open library.
    private func resolve() async {
        let recent = resume.recent(privateLibrary: model.inVault, limit: 24)
        let privateMode = model.inVault, token = model.epoch
        var found: [(entry: ExplorerEntry, point: ResumePoint)] = []
        for (key, point) in recent where found.count < 12 {
            if Task.isCancelled { return }
            if privateMode {
                guard let id = UUID(uuidString: key), await model.vault.isVisible(id), let item = try? await model.vault.item(id), !item.folder else { continue }
                found.append((AppModel.entry(item), point))
            } else {
                guard let url = try? model.publicStore.fileURL(key),
                      let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]), values.isRegularFile == true else { continue }
                let name = url.lastPathComponent
                found.append((ExplorerEntry(id: key, name: name, kind: FileKind(extension: url.pathExtension), size: Int64(values.fileSize ?? 0),
                                            modified: values.contentModificationDate ?? .distantPast, publicPath: key, thumbnail: PublicStore.thumbnail(at: url),
                                            location: PublicStore.parent(of: key)), point))
            }
        }
        guard !Task.isCancelled, token == model.epoch, privateMode == model.inVault else { return }
        items = found
    }
}
