import Foundation
import FileManagerCore

// Saving a finished download where it belongs, once, whatever interrupts it.
extension DownloadCenter {
    /// A durable transition is only needed at publication boundaries, never
    /// per network chunk or progress tick. A failed checkpoint keeps the spools.
    func sealBoundary(_ record: DownloadRecord, privately: Bool = true) async throws {
        guard records[record.id] != nil, !privately || vaultOpen else { throw CancellationError() }
        commit(record)
        let failed = await writer.flush()
        guard !failed.contains(.record(record.id, privately: privately, session: privately ? record.ownerSession : nil)) else {
            throw FMError.unsupported("The download checkpoint could not be saved. Its partial data was kept; resume to retry.")
        }
        try Task.checkCancellation()
    }

    func complete(_ id: UUID, record: inout DownloadRecord, saved: Saved, privately: Bool) async throws {
        if privately, record.terminalItem == nil, case .vaultItem(let output) = saved.location {
            record.terminalItem = output; record.terminalBytes = saved.size
            try await sealBoundary(record)
        }
        if !privately, case .publicPath(let path) = saved.location {
            // No temporary payload or publication intent is discarded until the
            // terminal receipt recording ALL selected outputs is on stable storage.
            guard let identity = saved.publicIdentity, PublishedDownload.identity(at: try publicStore.fileURL(path)) == identity else {
                throw FMError.unsupported("The saved output was moved or replaced before its download receipt could be recorded. Its remaining data was kept.")
            }
            try await persistReceipt(DownloadReceipt(id: id, name: saved.name, path: path, date: Date(), size: saved.size,
                                                     source: record.extraction ?? record.lookup ?? record.source, identity: identity, page: record.page, verified: saved.verified))
        }
        let action = (records[id] ?? record).afterwards
        records[id] = nil
        requeue.remove(id); suspended.remove(id)
        forget(id)
        if !(await writer.discard(id, privately: privately, session: record.ownerSession)) {
            notice = "The download was saved. Some temporary files could not be removed yet."
        }
        update(id) { item in
            item.state = .completed; item.name = saved.name; item.location = saved.location; item.folderName = saved.folder
            item.received = saved.size; item.total = saved.size; item.speed = 0; item.finished = Date(); item.detail = saved.note ?? record.plan?.quality
            item.fraction = nil; item.estimated = false; item.connections = 0; item.wait = nil; item.verified = saved.verified
        }
        guard let item = index[id]?.item else { return }
        if !privately { count(item) }
        announcer?(item)
        if let action { follower?(item, action) }
    }

    func publicSidecarFolder(_ saved: Saved) throws -> String {
        guard case .publicPath(let path) = saved.location else { throw FMError.invalidData }
        return saved.directory ? path : saved.folder
    }

    /// A selected caption may already be published, or atomically staged just
    /// before a crash. Neither case needs the original (possibly expired) URL.
    func restoreSidecar(name: String, beside saved: Saved, privately: Bool, transfer: UUID, output: UUID) async throws -> Bool {
        if privately { return try await vault.completedTransferItem(output, session: DownloadScope.session) != nil }
        let job = writer.folder(transfer)
        if try await publicStore.recoverDownload(in: job, output: output) != nil { return true }
        let staged = "caption-" + output.uuidString
        let file = try PathPolicy.child(staged, of: job)
        guard FileManager.default.fileExists(atPath: file.path) else { return false }
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, let bytes = values.fileSize else { throw FMError.invalidData }
        _ = try await publicStore.publishDownload(staged: staged, bytes: Int64(bytes), named: name, in: publicSidecarFolder(saved), job: job, output: output)
        return true
    }

    func saveSidecar(_ data: Data, name: String, beside saved: Saved, privately: Bool, transfer: UUID, output: UUID) async throws {
        if privately {
            guard case .vaultItem(let id) = saved.location else { throw FMError.invalidData }
            let item = try await vault.item(id)
            _ = try await vault.importData(data, name: name, parent: item.folder ? item.id : item.parent, uniquing: true, itemID: output, session: DownloadScope.session)
        } else {
            let job = writer.folder(transfer), staged = "caption-" + output.uuidString
            let file = try PathPolicy.child(staged, of: job)
            try await BackgroundWork.run { try DurableMetadata.write(data, to: file) }
            _ = try await publicStore.publishDownload(staged: staged, bytes: Int64(data.count), named: name, in: publicSidecarFolder(saved), job: job, output: output)
        }
    }

    // MARK: Destinations

    /// The public folder a finished download goes to (made when missing).
    func publicFolder(for record: DownloadRecord, name: String) async throws -> String {
        var base = settings.publicFolder
        if case .publicFolder(let path)? = record.destination { base = path }
        else if let ruled = DownloadRule.folder(settings.rules, hosts: [record.page?.host, record.source.host, record.file?.url.host], name: name) { base = ruled }
        if settings.organizeByKind, record.destination == nil, base == settings.publicFolder { base = base.isEmpty ? DownloadSettings.kindFolder(for: name) : base + "/" + DownloadSettings.kindFolder(for: name) }
        // The library and its standard folders exist (made again if removed through the Files app).
        try await publicStore.prepare()
        var current = ""
        for part in base.split(separator: "/").map(String.init) where !part.isEmpty {
            let next = current.isEmpty ? part : current + "/" + part
            let url = try publicStore.fileURL(next)
            var directory: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) {
                guard directory.boolValue else { throw FMError.unsupported("“\(next)” is a file, not a folder. Choose another download folder in Settings.") }
            } else {
                _ = try await publicStore.createFolder(part, in: current)
            }
            current = next
        }
        return current
    }

    /// The private folder a finished download goes to (made when missing).
    func vaultParent(for record: DownloadRecord, name: String, session given: UUID? = nil) async throws -> UUID? {
        guard let session = given ?? record.ownerSession ?? DownloadScope.session, await vault.matchesSession(session) else { throw FMError.locked }
        var parent: UUID?
        var chosen: UUID?? = nil
        let chosenByPerson = record.destination != nil
        if case .vaultFolder(let id)? = record.destination { chosen = .some(id) }
        else if let folder = vaultFolder?.id ?? nil { chosen = .some(folder) }
        if let chosen, let id = chosen {
            if await vault.isVisible(id), (try? await vault.item(id))?.folder == true { parent = id }
            else { parent = try await vault.folder(["Downloads"], under: nil, session: session) }
        } else if chosen != nil {
            parent = nil
        } else {
            parent = try await vault.folder(["Downloads"], under: nil, session: session)
        }
        if settings.organizeByKind, chosenByPerson == false { parent = try await vault.folder([DownloadSettings.kindFolder(for: name)], under: parent, session: session) }
        return parent
    }

    func vaultFolderName(_ id: UUID?) async -> String {
        guard let id, let item = try? await vault.item(id) else { return "Private Library" }
        return item.name
    }
}
