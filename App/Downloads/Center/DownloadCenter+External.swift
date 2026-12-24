import Foundation
import FileManagerCore

// Downloads WebKit writes itself, and documents the app makes.
extension DownloadCenter {
    /// A download WebKit writes itself (forms, page blobs, refused requests); it joins the list.
    func beginExternal(name: String, source: URL?, privately: Bool, cancel: (@MainActor () -> Void)? = nil) -> UUID {
        let id = UUID()
        if privately { externalOwners[id] = activeVaultSession }
        var item = DownloadItem(id: id, name: name, state: .downloading, isPrivate: privately, source: source)
        item.external = true
        lastPlace = max(lastPlace + 0.001, item.created.timeIntervalSinceReferenceDate); item.order = lastPlace
        // The same address failed here before: this one takes the place of that row.
        if let source {
            let failed = entries.filter { $0.isPrivate == privately && $0.phase == .stopped && $0.item.source == source && ($0.item.external || records[$0.id]?.webKitResponse == true) && !holdsResponse($0.id) }
            if let first = failed.first { item.order = first.order; remove(failed.map(\.id)) }
        }
        insert([item])
        if let cancel { externalCancels[id] = cancel }
        updateTicker()
        return id
    }
    /// A whole response of WebKit lies ready to be saved: that download can be finished without asking again.
    func holdsResponse(_ id: UUID) -> Bool {
        records[id]?.webKitResponse == true && FileManager.default.fileExists(atPath: writer.folder(id).appendingPathComponent("web-ready").path)
    }
    func externalProgress(_ id: UUID, received: Int64, total: Int64?) {
        guard let entry = index[id] else { return }
        let speed = entry.measure(received)
        update(id) { $0.received = received; $0.total = total; $0.speed = speed; $0.connections = 1 }
        summarize()
    }
    /// WebKit writes public one-use responses exactly once, into recoverable
    /// app-owned storage. Its delegate receives the path only after this record
    /// is durable, without blocking UIKit on a filesystem synchronization.
    func publicWebDestination(_ id: UUID, name: String, source: URL?) async throws -> URL {
        guard index[id]?.item.isPrivate == false else { throw CancellationError() }
        var record = DownloadRecord(id: id, source: source ?? URL(fileURLWithPath: "/"), kind: .file, name: name)
        record.webKitResponse = true
        records[id] = record
        writer.save(record, privately: false)
        let unsaved = await writer.flush()
        guard records[id] != nil else { throw CancellationError() }
        // Without the record the response is still kept; without its folder there is nowhere to put it.
        if unsaved.contains(.record(id, privately: false)) { try FileManager.default.createDirectory(at: writer.folder(id), withIntermediateDirectories: true) }
        return try PathPolicy.child("web-receiving", of: writer.folder(id))
    }

    func failExternal(_ id: UUID, error: Error) {
        externalOwners[id] = nil
        defer { updateTicker(); flushIfBackgroundIdle() }
        externalCancels[id] = nil
        var message = error is CancellationError ? "Cancelled" : FileJob.message(error)
        if var record = records[id], record.webKitResponse == true {
            message += " The browser response was kept; its one-time request will not be repeated."
            record.failure = message; records[id] = record; save(id)
            update(id) { $0.external = false }
        }
        update(id) { $0.state = .failed(message); $0.speed = 0 }
    }
    /// Moves a finished WebKit download into the download folder of its library.
    func finishExternal(_ id: UUID, file: URL, name: String) async {
        externalPublications.insert(id)
        defer { externalPublications.remove(id); updateTicker(); flushIfBackgroundIdle() }
        externalCancels[id] = nil
        guard let item = index[id]?.item else { try? FileManager.default.removeItem(at: file); return }
        if !item.isPrivate, let record = records[id], record.webKitResponse == true {
            update(id) { $0.state = .finishing; $0.speed = 0 }
            do {
                let job = writer.folder(id)
                guard file.standardizedFileURL == (try PathPolicy.child("web-receiving", of: job)).standardizedFileURL else { throw FMError.invalidPath }
                try await BackgroundWork.run { try PublicStore.confirmWebDownload(in: job) }
                guard records[id] != nil else { return }
                update(id) { $0.state = .queued; $0.external = false }; drain()
            } catch { failExternal(id, error: error) }
            return
        }
        defer { try? FileManager.default.removeItem(at: file) }
        update(id) { $0.state = .finishing; $0.speed = 0 }
        let record = DownloadRecord(id: id, source: item.source ?? URL(string: "https://localhost")!, kind: .file, name: name)
        do {
            let size = Int64((try? file.freshResourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            let saved: Saved
            if item.isPrivate {
                guard let owner = externalOwners[id], owner == activeVaultSession, vaultOpen else { throw FMError.locked }
                let parent = try await vaultParent(for: record, name: name, session: owner)
                let made = try await vault.importFile(file, name: name, parent: parent, session: owner)
                saved = Saved(location: .vaultItem(made.id), name: made.name, folder: await vaultFolderName(parent), size: size)
            } else {
                let target = try await publicFolder(for: record, name: name)
                let path = try await publicStore.adopt(file, named: name, in: target)
                saved = Saved(location: .publicPath(path), name: (path as NSString).lastPathComponent, folder: target, size: size)
            }
            finishExternalRow(id, saved: saved, source: item.source)
        } catch { failExternal(id, error: error) }
    }

    /// Saves bytes made in the app (a page saved as PDF, an article) like a finished download.
    func saveGenerated(_ data: Data, name: String, privately: Bool, session: UUID? = nil) async throws {
        guard !privately || (session != nil && session == activeVaultSession && vaultOpen) else { throw FMError.locked }
        try Task.checkCancellation()
        let id = beginExternal(name: name, source: nil, privately: privately)
        update(id) { $0.state = .finishing }
        let record = DownloadRecord(id: id, source: URL(fileURLWithPath: "/"), kind: .file, name: name)
        do {
            let size = Int64(data.count), saved: Saved
            if privately {
                let parent = try await vaultParent(for: record, name: name, session: session)
                // Do not put a plaintext PDF or article on disk just to read it
                // back into the vault. importStream writes only the final encrypted bytes.
                let item = try await vault.importStream(length: size, name: name, parent: parent, source: DataByteSource(data), session: session)
                saved = Saved(location: .vaultItem(item.id), name: item.name, folder: await vaultFolderName(parent), size: size)
            } else {
                let folder = try await publicFolder(for: record, name: name)
                let path = try await publicStore.save(data, named: name, in: folder)
                saved = Saved(location: .publicPath(path), name: (path as NSString).lastPathComponent, folder: folder, size: size)
            }
            guard !privately || (vaultOpen && session == activeVaultSession) else { throw FMError.locked }
            finishExternalRow(id, saved: saved, source: nil)
        } catch { failExternal(id, error: error); throw error }
    }

    private func finishExternalRow(_ id: UUID, saved: Saved, source: URL?) {
        externalOwners[id] = nil
        if case .publicPath(let path) = saved.location {
            remember(DownloadReceipt(id: id, name: saved.name, path: path, date: Date(), size: saved.size, source: source))
        }
        update(id) { $0.state = .completed; $0.name = saved.name; $0.location = saved.location; $0.folderName = saved.folder; $0.received = saved.size; $0.total = saved.size; $0.finished = Date(); $0.speed = 0 }
        guard let done = index[id]?.item else { return }
        if !done.isPrivate, source != nil { count(done) }
        announcer?(done)
    }
}
