import SwiftUI
import FileManagerCore

/// The color of folders: one calm tone for all of a library, and another for single folders. A folder's own is kept
/// with its description and picture, so it goes wherever the folder goes and costs no read of its own.
extension AppModel {
    /// What all folders of the library on screen have; nil is the standard tone.
    var folderTone: FolderTone? { inVault ? center.privateFolderTone : center.folderTone }
    func setFolderTone(_ tone: FolderTone?) {
        let tone = tone == .standard ? nil : tone
        guard tone != folderTone else { return }
        guard inVault else { center.folderTone = tone; return }
        guard let session = privateAlbumSession else { return }
        center.keepPrivateFolderTone(tone, session: session) { [weak self] error in self?.notice = "The folder color was not saved. " + FileJob.message(error) }
    }

    /// Folders of either library. Not albums, the private library's Public folder, or what lies in Recently Deleted.
    static func takesColor(_ entry: ExplorerEntry) -> Bool {
        entry.folder && entry.albumID == nil && !entry.inTrash && (entry.vaultID != nil || entry.publicPath?.isEmpty == false)
    }
    /// Gives folders a color of their own; nil: that of all folders.
    func setFolderTone(_ entries: [ExplorerEntry], to tone: FolderTone?) {
        let folders = entries.filter { Self.takesColor($0) && ofOpenLibrary($0) }, name = tone?.rawValue
        guard folders.contains(where: { $0.annotation?.folderTone != name }) else { return }
        let session = privateAlbumSession, ids = identitiesForAction(folders)
        startJob("Coloring " + Format.count(folders.count, "folder"), symbol: "paintpalette", weight: .light) { job in
            let ledger = UndoLedger(self, "Folder Color")
            // Whatever ends this, what was colored can be undone.
            defer { ledger.record() }
            let secret = folders.compactMap(\.vaultID)
            if !secret.isEmpty {
                guard let session else { throw FMError.locked }
                let before = try await self.vault.setFolderTones(Dictionary(secret.map { ($0, name) }, uniquingKeysWith: { first, _ in first }), session: session)
                ledger.add(.vaultToned(before.map { .init(id: $0.key, from: $0.value, to: name) }))
            }
            for folder in folders where folder.vaultID == nil {
                try Task.checkCancellation()
                guard let path = folder.publicPath, let identity = ids[path] else { continue }
                do {
                    let before = try await self.publicStore.setFolderTone(path, tone: name, expectedIdentity: identity)
                    if before != name { ledger.toned(path, identity, from: before, to: name) }
                } catch { job.fail(folder.name, error) }
            }
            self.announce(job, "Colored " + Format.count(folders.count, "folder"), symbol: "paintpalette.fill", undo: ledger.record())
        }
    }
}

/// Folder Color…: the tones as small folders, and the first of the chosen folders as it will look.
struct FolderColorPanel: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let folders: [ExplorerEntry]
    @State private var choice: FolderTone?

    init(folders: [ExplorerEntry]) {
        self.folders = folders
        _choice = State(initialValue: folders.first.flatMap { $0.annotation?.folderTone }.flatMap(FolderTone.init(rawValue:)))
    }
    private var changes: Bool { folders.contains { $0.annotation?.folderTone != choice?.rawValue } }
    var body: some View {
        PanelSheet("Folder Color", size: .small, close: .cancel, confirm: PanelAction("Set", enabled: changes, id: "folderColor.set") { model.setFolderTone(folders, to: choice); dismiss() }) {
            ScrollView {
                VStack(spacing: Design.Space.l) {
                    if let first = folders.first { preview(first) }
                    Card {
                        ToneGrid(selection: choice, all: model.folderTone ?? .standard) { choice = $0 }
                    }
                    Text("Default follows the color of all folders, in Settings under Files & Folders.").font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .padding(Design.Space.l)
            }
            .pageBackground(Design.Topic.calm.color)
        }
    }
    private func preview(_ folder: ExplorerEntry) -> some View {
        let tone = choice ?? model.folderTone ?? .standard
        return VStack(spacing: Design.Space.s) {
            PeekReader(folder, model: model, active: !model.obscured) { peek in
                FolderArtwork(entry: folder, artwork: nil, peek: peek, style: TileStyle(obscured: model.obscured, session: model.presentationID, pictureSide: 170), model: model, tone: tone)
            }
            .frame(width: 190, height: 140)
            Text(folders.count == 1 ? folder.name : Format.count(folders.count, "folder")).font(.headline).lineLimit(1)
        }
        .padding(Design.Space.l).frame(maxWidth: .infinity)
        .cardSurface(tint: Design.color(tone))
        .motion(Design.Motion.quick, value: tone)
        .accessibilityElement(children: .combine)
    }
}

/// The tones to choose from, each a small folder.
struct ToneGrid: View {
    @EnvironmentObject private var model: AppModel
    /// Nil is Default, offered when `all` tells which one that is.
    let selection: FolderTone?
    let all: FolderTone?
    let choose: (FolderTone?) -> Void
    var body: some View {
        TileGrid(minimum: 84, spacing: Design.Space.m) {
            if let all { swatch(nil, shown: all, title: "Default") }
            ForEach(FolderTone.allCases, id: \.self) { tone in swatch(tone, shown: tone, title: tone.title) }
        }
        .motion(Design.Motion.quick, value: selection)
    }
    private func swatch(_ tone: FolderTone?, shown: FolderTone, title: String) -> some View {
        let selected = selection == tone
        return Button { Haptics.select(); choose(tone) } label: {
            VStack(spacing: 6) {
                FolderPicture(look: FolderLook(tint: Design.color(shown)), peek: nil, filled: true, style: TileStyle(), model: model).frame(width: 58, height: 46)
                Text(title).font(.caption.weight(selected ? .semibold : .regular)).foregroundStyle(selected ? Color.primary : Color.secondary).lineLimit(1).minimumScaleFactor(0.8)
            }
            .padding(.vertical, Design.Space.s).frame(maxWidth: .infinity, minHeight: 72)
            .background { if selected { RoundedRectangle.rounded(Design.Radius.control).fill(Design.accent.opacity(0.14)) } }
            .overlay { RoundedRectangle.rounded(Design.Radius.control).strokeBorder(Design.accent, lineWidth: selected ? 2 : 0) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.press).hovers(.highlight, radius: Design.Radius.control)
        .accessibilityElement(children: .ignore).accessibilityLabel(title)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("folderColor." + (tone?.rawValue ?? "default"))
    }
}
