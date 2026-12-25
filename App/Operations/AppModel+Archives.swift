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
        if ExplorerArrangement.pathExtension(archive) != "zip" { archive += ".zip" }
        do { try PathPolicy.filename(archive); try PathPolicy.filename((archive as NSString).deletingPathExtension) }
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
                let stem = (name as NSString).deletingPathExtension
                let container = staging.appendingPathComponent(stem.isEmpty ? "Archive" : stem, isDirectory: true)
                try FileManager.default.createDirectory(at: container, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
                try await self.materializeVault(items, into: container, session: session)
                let zip = try await BackgroundWork.run {
                    let zip = try PublicStore.zip(container, into: staging)
                    // Room for the archive on its way into the library.
                    try? FileManager.default.removeItem(at: container)
                    return zip
                }
                let made = try await self.vault.importFile(zip, name: name, parent: parent, session: session)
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
    /// Extracts an archive into a new folder beside it, or into `target`. The folder appears when everything is in it.
    func extract(_ entry: ExplorerEntry, into target: FolderTarget? = nil) {
        guard entry.kind == .archive, !entry.inTrash else { return }
        let stem = (entry.name as NSString).deletingPathExtension
        let name = FileNaming.accepted(stem, otherwise: "Archive"), session = privateAlbumSession
        do { try PathPolicy.filename(name) } catch { notice = FileJob.message(error); return }
        startJob("Extracting “" + entry.name + "”", symbol: "archivebox") { job in
            let ledger = UndoLedger(self, "Extract"), file = try await self.open(entry)
            defer { if let reader = file.reader { reader.revoke(); Task { await self.vault.release(reader) } } }
            let staging = try StagingArea.freshURL()
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
            defer { try? FileManager.default.removeItem(at: staging) }
            let output = staging.appendingPathComponent(name, isDirectory: true)
            let skipped = try await BackgroundWork.run { () throws -> [String] in
                // A ZIP knows its size beforehand; for the rest the bar only says that it moves.
                let total = file.entry.isZip ? (try? ArchiveView.Contents(file))?.bytes ?? 0 : 0
                var source = file.url
                if source == nil, let reader = file.reader {
                    let copy = staging.appendingPathComponent("Source." + entry.ext)
                    try Self.write(reader, to: copy); source = copy
                }
                guard let source else { throw FMError.invalidData }
                let skipped = try ArchiveEngine.extract(url: source, destination: output) { done in
                    if total > 0 { job.report(CrossingProgress(bytesDone: done, bytesTotal: total, itemsDone: 0, itemsTotal: 0)) }
                }
                if file.url == nil { try? FileManager.default.removeItem(at: source) }
                return skipped
            }
            if entry.vaultID != nil {
                guard let session else { throw FMError.locked }
                var parent = entry.parentID
                if case .vaultFolder(let chosen)? = target { parent = chosen }
                var begun: UUID?
                do {
                    let made = try await self.importVaultFolder(output, parent: parent, session: session, created: { begun = $0 })
                    if let begun { ledger.add(.vaultAdded([begun])) }
                    self.reveal(made, of: job)
                } catch {
                    // Half an archive is no use; the archive itself is still there.
                    if let begun { await self.takeBack([begun], session: session) }
                    throw error
                }
            } else if let path = entry.publicPath {
                var folder = PublicStore.parent(of: path)
                if case .publicFolder(let chosen)? = target { folder = chosen }
                let receipt = try await self.publicStore.adoptPublication(output, named: name, in: folder)
                ledger.added(receipt); self.reveal(receipt.path, of: job)
            }
            for link in skipped { job.fail(ItemFailure(name: link, message: "Links are left out.")) }
            self.announce(job, "Extracted “" + entry.name + "”", symbol: "archivebox", undo: ledger.record())
        }
    }
}

extension ExplorerEntry {
    var isZip: Bool { ["zip", "jar", "apk", "ipa"].contains(ext) }
}
