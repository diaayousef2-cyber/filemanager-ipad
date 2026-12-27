import AVFoundation
import FileManagerCore

extension AppModel {
    /// Bake the Photos edit into a new movie before optionally trashing the verified original.
    func makeFullVideo(_ item: MediaItem, keepOriginal: Bool) {
        guard let playback = item.playback, playback.editedRecording, let asset = playback.asset,
              !item.file.entry.inTrash else { return }
        let source = item.file.entry, opened = item.file.id, window = item.id
        let token = privateAlbumSession, reader = item.file.reader
        let seconds = playback.seconds, resume = playback.playing
        playback.pause()
        let name = MediaOutputName.stem(source.name, fallback: "Video") + ".mp4"
        startJob("Making “" + name + "” a full video", symbol: "film.stack") { job in
            // Bind a potential replacement to the original listing *before* a long render.
            let original: PublicFileRevision?
            if !keepOriginal, let path = source.publicPath, let identity = source.publicIdentity {
                original = try? await Self.publicMovie(path, in: self.publicStore, matching: identity).revision
                if let original, original.size != source.size || abs(original.modified.timeIntervalSince(source.modified)) > 0.000_001 {
                    throw FMError.conflict
                }
            } else { original = nil }

            let directory = try StagingArea.freshURL()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
            defer { try? FileManager.default.removeItem(at: directory) }
            let output = directory.appendingPathComponent("Output.mp4")
            var settings = VideoExportSettings()
            settings.codec = .hevc; settings.quality = .high; settings.maxSide = nil; settings.audioKbps = 256
            var work = MediaEncoder.Job(asset: asset, format: .video, video: settings)
            // It takes the recording's place: its date and place go with it.
            work.metadata = (try? await asset.load(.metadata)) ?? []
            work.videoComposition = try await VideoRendering.composition(asset: asset, edits: VideoEdits(), maxSide: ExportPlanning.maxVideoSide)
            try await MediaEncoder.export(work, to: output) { fraction in job.report(Int(fraction * 1000), 1000) }
            try await MediaEncoder.verify(output, against: asset)
            if !keepOriginal { try? FileManager.default.setAttributes([.modificationDate: source.modified], ofItemAtPath: output.path) }

            let result = try await self.publishFullVideo(output, named: name, beside: source, original: original,
                                                        reader: reader, session: token, replace: !keepOriginal)
            if source.vaultID != nil, self.privateAlbumSession != token { return }
            let undo = result.change.flatMap { self.recordUndo("Make Full Video", privateLibrary: source.vaultID != nil, [$0]) }
            if result.change != nil {
                // Close other copies of the verified original, never a new occupant of its path.
                for other in Array(self.stage.items.values) where other.id != window && other.file.entry.id == source.id
                    && other.file.entry.publicIdentity == source.publicIdentity && other.file.entry.storage == source.storage {
                    self.stage.close(other.id, gracefully: false)
                }
            }
            // Reopen only AFTER final rename, and only if the user hasn't already changed media.
            if self.stage.items[window]?.file.id == opened {
                await self.stage.reopen(window, with: result.entry, at: seconds, playing: resume)
            }
            self.refreshSoon()
            let suffix = result.change == nil ? (keepOriginal ? "" : "; the original was kept") : "; the original is in Recently Deleted"
            self.announce(job, "Saved “" + result.entry.name + "”" + suffix, symbol: "film.stack.fill", undo: undo)
        }
    }

    /// The retained output and the original are checked inside the same store mutation. A
    /// replaced source is not an error in the *export*: the completed new file is kept.
    func publishFullVideo(_ output: URL, named name: String, beside source: ExplorerEntry, original: PublicFileRevision?,
                          reader: CryptoReader?, session token: UUID?, replace: Bool) async throws -> (entry: ExplorerEntry, change: ReversibleChange?) {
        try Task.checkCancellation()
        if let id = source.vaultID {
            guard let token, privateAlbumSession == token, let reader, let storage = source.storage,
                  reader.id == storage else { throw FMError.locked }
            let item = try await vault.item(id)
            guard !item.folder, item.trashed == nil, item.storageID == storage else { throw FMError.conflict }
            let made = try await vault.importFile(output, name: name, parent: item.parent, session: token)
            var entry = Self.entry(made)
            guard replace, privateAlbumSession == token else { return (entry, nil) }
            // Both original and output are in Documents, where a connected computer can edit
            // their objects. Validate their exact opened revisions again at the destructive step.
            guard let keptReader = try? await vault.reader(for: made.id, session: token) else { return (entry, nil) }
            let witnesses = [id: reader.openingRevision, made.id: keptReader.openingRevision]
            await vault.release(keptReader)
            let gone: [VaultUndoReceipt]
            do {
                gone = try await vault.trashPublications([id], expectedStorage: [id: storage], keeping: [id: (made.id, made.storageID)],
                                            scanStamps: witnesses, session: token)
            } catch { return (entry, nil) }
            if entry.name != name, (try? await vault.rename(made.id, name: name, session: token)) != nil { entry.name = name }
            return (entry, .vaultTrashed(gone))
        }

        guard let originalPath = source.publicPath else { throw FMError.invalidPath }
        let folder = (originalPath as NSString).deletingLastPathComponent
        guard let outputIdentity = try await BackgroundWork.run({ PublicFileIdentity.read(output) }) else { throw FMError.invalidData }
        let path = try await publicStore.adopt(output, named: name, in: folder)
        let made = try await Self.publicMovie(path, in: publicStore, matching: outputIdentity)
        var entry = made.entry
        guard replace, let original, source.publicIdentity == original.identity, path != originalPath else { return (entry, nil) }
        let trashed: [UUID]
        do {
            trashed = try await publicStore.moveToTrash([originalPath], expected: [originalPath: original],
                                                        keeping: [originalPath: (path, made.revision)])
        } catch { return (entry, nil) }
        guard !trashed.isEmpty else { return (entry, nil) }
        if entry.name != name, let renamed = try? await publicStore.rename(path, to: name, expectedIdentity: made.revision.identity) {
            entry.publicPath = renamed; entry.id = renamed; entry.name = (renamed as NSString).lastPathComponent
        }
        return (entry, .publicTrashed(trashed))
    }

    /// No directory scan for one file; a real size, date and identity travel with the result
    /// when playback resumes, so subsequent album/undo/replace actions see the right file.
    nonisolated static func publicMovie(_ path: String, in store: PublicStore, matching id: PublicFileIdentity) async throws
        -> (entry: ExplorerEntry, revision: PublicFileRevision) {
        try await BackgroundWork.run {
            let url = try store.fileURL(path), stamp = try DuplicateFileStamp(url)
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            guard PublicFileIdentity(attributes: attrs) == id, let date = attrs[.modificationDate] as? Date,
                  let size = (attrs[.size] as? NSNumber)?.int64Value, stamp.describes(id, size: size, modified: date),
                  stamp.matches(url) else { throw FMError.conflict }
            return (ExplorerEntry(id: path, name: (path as NSString).lastPathComponent, kind: .video, size: size,
                                  modified: date, publicPath: path, publicIdentity: id),
                    PublicFileRevision(identity: id, size: size, modified: date, observation: stamp))
        }
    }
}
