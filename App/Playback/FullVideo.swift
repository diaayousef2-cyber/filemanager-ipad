import AVFoundation
import FileManagerCore

extension AppModel {
    /// An edited recording (trimmed or slowed in Photos) written out as the video it shows: the
    /// edit alone, encoded as HEVC at the source's size and frame rate, saved beside the original
    /// and played on in its window from the same moment. Replacing, the original goes to Recently
    /// Deleted (with Undo) and the new file takes its name where it can.
    func makeFullVideo(_ item: MediaItem, keepOriginal: Bool) {
        guard let playback = item.playback, playback.editedRecording, let asset = playback.asset else { return }
        let source = item.file.entry, window = item.id
        let seconds = playback.seconds, resume = playback.playing
        playback.pause()
        var stem = String((source.name as NSString).deletingPathExtension.prefix(180))
        if stem.isEmpty { stem = "Video" }
        let name = stem + ".mp4"
        startJob("Making “" + name + "” a full video", symbol: "film.stack") { job in
            let directory = try StagingArea.freshURL()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
            defer { try? FileManager.default.removeItem(at: directory) }
            let output = directory.appendingPathComponent("Output.mp4")
            var settings = VideoExportSettings()
            settings.codec = .hevc; settings.quality = .high; settings.maxSide = nil; settings.frameRate = nil; settings.audioKbps = 256
            var work = MediaEncoder.Job(asset: asset, format: .video, video: settings)
            work.videoComposition = try await VideoRendering.composition(asset: asset, edits: VideoEdits(), maxSide: ExportPlanning.maxVideoSide)
            try await MediaEncoder.export(work, to: output) { fraction in job.report(Int(fraction * 1000), 1000) }
            try Task.checkCancellation()

            // The new file beside the original.
            var made: ExplorerEntry
            if let id = source.vaultID {
                let original = try await self.vault.item(id)
                made = Self.entry(try await self.vault.importFile(output, name: name, parent: original.parent))
            } else {
                let folder = source.publicPath.map { ($0 as NSString).deletingLastPathComponent } ?? "Downloads"
                let path = try await self.publicStore.adopt(output, named: name, in: folder)
                made = Self.publicVideo(path)
            }
            // It plays on in the window, where the original was.
            await self.stage.reopen(window, with: made, at: seconds, playing: resume)

            var undo: UUID?
            if !keepOriginal {
                let change: ReversibleChange
                if let id = source.vaultID {
                    try await self.vault.moveToTrash([id])
                    change = .vaultTrashed([id])
                } else if let path = source.publicPath {
                    change = .publicTrashed(try await self.publicStore.moveToTrash([path]))
                } else { change = .publicTrashed([]) }
                self.stage.close(showing: [source.id])
                undo = self.recordUndo("Make Full Video", privateLibrary: source.vaultID != nil, [change])
                // An original that was already an MPEG-4 file leaves its name free for the new one.
                if made.name != name {
                    if let id = made.vaultID, (try? await self.vault.rename(id, name: name)) != nil { made.name = name }
                    else if let path = made.publicPath, let renamed = try? await self.publicStore.rename(path, to: name) { made = Self.publicVideo(renamed) }
                }
            }
            self.refreshSoon()
            self.announce(job, "“" + made.name + "” is now a full video" + (keepOriginal ? "" : "; the original is in Recently Deleted"), symbol: "film.stack.fill", undo: undo)
        }
    }

    private static func publicVideo(_ path: String) -> ExplorerEntry {
        ExplorerEntry(id: path, name: (path as NSString).lastPathComponent, kind: .video, size: 0, modified: Date(), publicPath: path)
    }
}
