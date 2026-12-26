import Foundation
import FileManagerCore

extension AppModel {
    func compress(_ entries: [ExplorerEntry], name: String) {
        let items = entries.filter { !$0.inTrash && $0.id != Self.publicMirrorID }
        guard let first = items.first else { return }
        guard items.allSatisfy({ ($0.vaultID != nil) == (first.vaultID != nil) }) else {
            notice = "Choose items from a single library to make an archive."; return
        }
        var archive = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if archive.isEmpty { archive = items.count == 1 ? FileNaming.accepted(items[0].name, otherwise: "Archive") : "Archive" }
        if ArchiveFormat(name: archive) == nil { archive += ".zip" }
        let format = ArchiveFormat(name: archive) ?? .zip
        do { try PathPolicy.filename(archive); try PathPolicy.filename(ArchiveFormat.stem(of: archive)) }
        catch { notice = FileJob.message(error); return }
        let encrypted = first.vaultID != nil, parent = first.parentID, name = archive, session = privateAlbumSession
        startJob("Compressing " + Format.count(items.count, "item"), symbol: "archivebox") { job in
            let ledger = UndoLedger(self, "Compress")
            if encrypted {
                guard let session else { throw FMError.locked }
                // Plaintext exists only in protected, app-private staging for the
                // duration of the zip, then the archive is encrypted into the library.
                let staging = try StagingArea.freshURL()
                try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
                defer { try? FileManager.default.removeItem(at: staging) }
                let stem = ArchiveFormat.stem(of: name)
                let container = staging.appendingPathComponent(stem.isEmpty ? "Archive" : stem, isDirectory: true)
                try FileManager.default.createDirectory(at: container, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
                try await self.materializeVault(items, into: container, session: session)
                let packed = try await BackgroundWork.run {
                    let packed = try PublicStore.pack(container, into: staging, as: format)
                    // Room for the archive on its way into the library.
                    try? FileManager.default.removeItem(at: container)
                    return packed
                }
                let made = try await self.vault.importFile(packed, name: name, parent: parent, session: session)
                ledger.add(.vaultAdded([made.id])); self.reveal(made.id.uuidString, of: job)
            } else {
                let paths = try items.map { entry -> String in
                    _ = try self.publicExportURL(entry); guard let path = entry.publicPath else { throw FMError.invalidPath }; return path
                }
                guard let first = paths.first else { throw FMError.invalidPath }
                let receipt = try await self.publicStore.compressPublication(paths, in: PublicStore.parent(of: first), name: name)
                ledger.added(receipt); self.reveal(receipt.path, of: job)
            }
            if job.privateLibrary == self.inVault { self.selecting = false }
            self.announce(job, "Created “" + name + "”", symbol: "archivebox.fill", undo: ledger.record())
        }
    }
    /// Extracts an archive into a new folder beside it, or into `target`. Only a complete vault import receives the finished name; interrupted work stays identifiable.
    /// - Parameter salvaging: of a damaged archive, everything that can be read.
    @discardableResult
    func extract(_ entry: ExplorerEntry, into target: FolderTarget? = nil, salvaging: Bool = false) -> FileJob? {
        guard entry.kind == .archive, !entry.inTrash else { return nil }
        let name = FileNaming.accepted(ArchiveFormat.stem(of: entry.name), otherwise: "Archive"), session = privateAlbumSession
        do { try PathPolicy.filename(name) } catch { notice = FileJob.message(error); return nil }
        return startJob("Extracting “" + entry.name + "”", symbol: "archivebox", onError: { [weak self] error in
            guard let self else { return }
            // Part of it is better than nothing, but only when it is asked for: a folder with holes in it must not look whole.
            guard error is ArchiveEngine.Damage, !salvaging else { self.notice = FileJob.message(error); return }
            self.question = Confirmation("Extract what can be read?", message: ArchiveEngine.Damage.reason + " What is whole in “" + entry.name + "” can still be taken out. The archive itself stays as it is.",
                                         action: "Extract What Is Readable", destructive: false) { [weak self] in self?.extract(entry, into: target, salvaging: true) }
        }) { job in
            let ledger = UndoLedger(self, "Extract"), file = try await self.open(entry)
            defer { if let reader = file.reader { reader.revoke(); Task { await self.vault.release(reader) } } }
            let staging = try StagingArea.freshURL()
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
            defer { try? FileManager.default.removeItem(at: staging) }
            let output = staging.appendingPathComponent(name, isDirectory: true)
            let (left, folder) = try await BackgroundWork.run { () throws -> (ArchiveEngine.Outcome, URL) in
                // A ZIP knows its size beforehand; for the rest the bar only says that it moves.
                let total = file.entry.isZip ? (try? ArchiveView.Contents(file))?.bytes ?? 0 : 0
                var source = file.url
                if source == nil, let reader = file.reader {
                    // Under its own name: a single packed file is called after its archive.
                    let place = staging.appendingPathComponent(UUID().uuidString, isDirectory: true)
                    try FileManager.default.createDirectory(at: place, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
                    let copy = place.appendingPathComponent(entry.name)
                    try Self.write(reader, to: copy); source = copy
                }
                guard let source else { throw FMError.invalidData }
                let left = try ArchiveEngine.extract(url: source, destination: output, salvaging: salvaging) { done in
                    if total > 0 { job.report(CrossingProgress(bytesDone: done, bytesTotal: total, itemsDone: 0, itemsTotal: 0)) }
                }
                if file.url == nil { try? FileManager.default.removeItem(at: source) }
                guard !left.whole else { return (left, output) }
                // A folder with holes in it says so for good, not only while the message shows.
                let marked = staging.appendingPathComponent(ArchiveUnpacker.incomplete(name, folder: true), isDirectory: true)
                try FileManager.default.moveItem(at: output, to: marked)
                return (left, marked)
            }
            if entry.vaultID != nil {
                guard let session else { throw FMError.locked }
                var parent = entry.parentID
                if case .vaultFolder(let chosen)? = target { parent = chosen }
                let made = try await self.publishPrivateExtraction(named: folder.lastPathComponent, parent: parent, session: session) { candidate in
                    try await self.importVaultChildren(of: folder, into: candidate.id, session: session, strict: true)
                }
                ledger.add(.vaultAdded([made.id])); self.reveal(made.id.uuidString, of: job)
            } else if let path = entry.publicPath {
                var parent = PublicStore.parent(of: path)
                if case .publicFolder(let chosen)? = target { parent = chosen }
                let receipt = try await self.publicStore.adoptPublication(folder, named: folder.lastPathComponent, in: parent)
                ledger.added(receipt); self.reveal(receipt.path, of: job)
            }
            for link in left.skipped { job.fail(ItemFailure(name: link, message: "Links are left out.")) }
            for name in left.damaged { job.fail(ItemFailure(name: name, message: "It could not be read, or only in part.")) }
            if !left.whole, left.damaged.isEmpty { job.fail(ItemFailure(name: entry.name, message: "It ends too early. There may have been more in it.")) }
            self.announce(job, (!left.whole ? "Extracted what can be read of “" : "Extracted “") + entry.name + "”", symbol: "archivebox", undo: ledger.record())
        }
    }
    /// The candidate's first journal record already says it is unfinished. Lock, process death,
    /// a full disk or a failed copy cannot expose partial contents under the finished name.
    /// A failed fill keeps recoverable children: another window may have added items, too.
    func publishPrivateExtraction(named name: String, parent: UUID?, session: UUID,
                                  fill: (LibraryItem) async throws -> Void) async throws -> LibraryItem {
        let pending = try await vault.createFolder(name: FileNaming.accepted("Unfinished extraction - " + name),
                                                   parent: parent, uniquing: true, session: session)
        try await fill(pending)
        try Task.checkCancellation()
        // Same session, same UUID, same parent and exact original root name. If someone
        // renamed or moved it meanwhile, leave it alone. A competing final name is kept.
        let publish = VaultNamedMove(id: pending.id, expected: .init(pending), parent: parent, name: name)
        guard let made = try await vault.moveWithNames([publish], session: session).first else { throw FMError.invalidData }
        return made
    }

}

extension ExplorerEntry {
    var isZip: Bool { ["zip", "jar", "apk", "ipa"].contains(ext) }
}
