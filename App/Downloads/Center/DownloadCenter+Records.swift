import Foundation
import FileManagerCore

// What is on disk: unfinished downloads, receipts of finished ones, and the statistics.
extension DownloadCenter {
    static func item(for record: DownloadRecord, privately: Bool) -> DownloadItem {
        var item = DownloadItem(id: record.id, name: record.name, state: .paused, stream: record.kind == .stream, live: record.record, created: record.created,
                                isPrivate: privately, source: record.extraction ?? record.lookup ?? record.source, page: record.page)
        item.connectionChoice = record.connections; item.afterwards = record.afterwards ?? .nothing
        item.extracted = record.extraction != nil
        item.priority = record.priority ?? .normal; item.order = record.place; item.speedLimit = record.speedLimit
        if record.expired { item.state = .expired; item.wantsLogin = record.wantsLogin == true }
        else if record.changed { item.state = .changed; item.detail = record.failure }
        else if record.retryAt != nil, !record.paused { item.state = .queued }
        else if let failure = record.failure { item.state = .failed(failure) }
        else if !record.paused { item.state = .queued }
        if let file = record.file {
            guard validFileLayout(file) else { item.state = .failed(invalidCheckpoint); return item }
            item.received = file.saved; item.total = file.total
            if file.total != nil || file.rangesRefused == true { item.resumable = file.ranges && file.rangesRefused != true }
        }
        if let progress = record.stream, record.plan != nil || record.planReference != nil {
            guard let totals = streamTotals(progress, plan: record.plan, referencedPieces: record.planReference?.pieceCount) else {
                item.state = .failed(invalidCheckpoint); return item
            }
            item.received = totals.bytes; item.pieces = .init(done: totals.done, total: totals.total)
            item.detail = record.plan?.quality ?? record.planReference?.quality
        }
        if let capture = record.capture { item.received = capture.bytes; item.fraction = capture.fraction; item.detail = capture.info.flatMap(Self.quality) }
        return item
    }

    /// The row of a download whose record cannot be read: what it has stays until the person removes it.
    static func unreadable(_ id: UUID, privately: Bool) -> DownloadItem {
        DownloadItem(id: id, name: "Unfinished download", state: .failed("Partial files were kept because the resume record couldn’t be read. " + (privately ? "Lock and open the library" : "Relaunch") + " to retry, or remove this item to discard them."), isPrivate: privately)
    }

    static let invalidCheckpoint = "The saved download progress is invalid. Your partial files were kept."

    static func validFileLayout(_ file: FileCheckpoint) -> Bool {
        guard (0...DownloadPolicy.maximum).contains(file.sequential) else { return false }
        guard let total = file.total else { return file.blocks == nil }
        guard (0...DownloadPolicy.maximum).contains(total), file.sequential <= total else { return false }
        guard let blocks = file.blocks else { return true }
        return file.sequential == 0 && blocks.count == Int((total + BlockMap.size - 1) / BlockMap.size)
    }

    // A decoded checkpoint is not trusted until these bounds hold. One pass over
    // tracks only; do not load the journal's piece pages merely to draw a row.
    static func streamTotals(_ progress: StreamProgress, plan: StreamPlan?, referencedPieces: Int?) -> (bytes: Int64, done: Int, total: Int)? {
        guard (1...256).contains(progress.tracks.count) else { return nil }
        let limit = DownloadPlanJournal.maxPieces
        var bytes: Int64 = 0, done = 0, total = 0
        if let plan {
            guard plan.tracks.count == progress.tracks.count else { return nil }
        } else {
            guard let referencedPieces, (0...limit).contains(referencedPieces) else { return nil }
            total = referencedPieces
        }
        for (index, track) in progress.tracks.enumerated() {
            guard let retained = track.retained, (0...(limit - done)).contains(track.appended),
                  track.seconds.isFinite, track.seconds >= 0 else { return nil }
            if let plan {
                let count = plan.tracks[index].pieces.count
                guard count <= limit - total, track.appended <= count,
                      (track.wholePrefix ?? 0) == 0 || (track.appended < count && plan.tracks[index].pieces[track.appended].wholeResource == true) else { return nil }
                total += count
            }
            // At most 256 validated 1-TiB tracks can be summed, including a large multitrack job.
            bytes += retained; done += track.appended
        }
        return done <= total ? (bytes, done, total) : nil
    }

    // MARK: Public records and receipts

    func loadPublic() {
        let root = transferRoot, store = publicStore, library = publicStore.root
        Task {
            let loaded: ([DownloadRecord], [DownloadReceipt], [UUID], DownloadStatistics?) = await BackgroundWork.runOrEmpty {
                var records: [DownloadRecord] = [], unreadable: [UUID] = []
                let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
                for name in names {
                    guard let id = UUID(uuidString: name) else { continue }
                    let folder = root.appendingPathComponent(name)
                    guard let attributes = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                          attributes.isDirectory == true, attributes.isSymbolicLink != true else { continue }
                    let file = folder.appendingPathComponent("record.json")
                    if let data = try? BoundedIO.read(file, limit: 64 * 1_048_576), let record = try? RecordCoding.decoder.decode(DownloadRecord.self, from: data), record.id == id {
                        records.append(record)
                    } else { unreadable.append(id) }
                    // A temporarily unreadable checkpoint is not permission to delete
                    // the user's partial file. Only an explicit removal clears it.
                }
                let receipts = (try? BoundedIO.read(root.appendingPathComponent("Receipts.json"), limit: 4 * 1_048_576))
                    .flatMap { try? JSONDecoder().decode([DownloadReceipt].self, from: $0) } ?? []
                // Keep identity-bearing history after external moves, without a library walk
                // at every launch. A receipt suppressing leftover staged bytes is different:
                // verify its output, batching only those few unresolved identities in one scan.
                let pending = Set(records.map(\.id)).union(unreadable)
                var history: [DownloadReceipt] = [], missing: [DownloadReceipt] = []
                for receipt in receipts.prefix(300) {
                    let url = try? PathPolicy.child(receipt.path, of: library)
                    if let expected = receipt.identity {
                        if !pending.contains(receipt.id) || url.flatMap(PublishedDownload.identity) == expected { history.append(receipt) }
                        else { missing.append(receipt) }
                    } else if !pending.contains(receipt.id), let url, FileManager.default.fileExists(atPath: url.path) {
                        history.append(receipt) // never authorizes file actions or finalizes a partial.
                    }
                }
                if !missing.isEmpty, let paths = try? store.albumOriginalSearch(Set(missing.compactMap(\.identity)), published: true).paths {
                    for var receipt in missing {
                        guard let identity = receipt.identity, let path = paths[identity], let url = try? store.fileURL(path),
                              PublishedDownload.identity(at: url) == identity else { continue }
                        receipt.path = path; history.append(receipt)
                    }
                    history.sort { $0.date > $1.date }
                }
                let numbers = (try? BoundedIO.read(root.appendingPathComponent("Statistics.json"), limit: 1_048_576)).flatMap { try? JSONDecoder().decode(DownloadStatistics.self, from: $0) }
                return (records, history, unreadable, numbers)
            }
            // A verified terminal receipt was saved only after all selected
            // outputs. It wins over stale or partially removed checkpoint files.
            let terminal = Set(loaded.1.compactMap { $0.identity != nil ? $0.id : nil })
            let stale = Set(loaded.0.map(\.id)).union(loaded.2).intersection(terminal)
            var rows: [DownloadItem] = []
            if let numbers = loaded.3 { statistics = numbers.merging(statistics) }
            for id in loaded.2 where !terminal.contains(id) && records[id] == nil && running[id] == nil && index[id] == nil {
                unreadablePartials.insert(id)
                rows.append(Self.unreadable(id, privately: false))
            }
            for record in loaded.0 where !terminal.contains(record.id) && records[record.id] == nil {
                records[record.id] = record
                lastPlace = max(lastPlace, record.place)
                rows.append(Self.item(for: record, privately: false))
            }
            // An in-memory save can finish while startup is still reading old receipts.
            // Merge before the first write so neither side can erase the other.
            var seen = Set(receipts.map(\.id))
            receipts += loaded.1.filter { seen.insert($0.id).inserted }
            if receipts.count > 300 { receipts.removeLast(receipts.count - 300) }
            receiptsLoaded = true
            for waiter in receiptWaiters { waiter.resume() }
            receiptWaiters.removeAll()
            if receiptsDirty { saveReceipts() }
            for receipt in receipts where index[receipt.id] == nil {
                rows.append(DownloadItem(id: receipt.id, name: (receipt.path as NSString).lastPathComponent, state: .completed, received: receipt.size, total: receipt.size,
                                         created: receipt.date, finished: receipt.date, location: .publicPath(receipt.path), outputIdentity: receipt.identity,
                                         folderName: (receipt.path as NSString).deletingLastPathComponent, source: receipt.source, page: receipt.page, verified: receipt.verified))
            }
            insert(rows)
            drain()
            for id in stale where records[id] == nil && running[id] == nil { _ = await writer.discard(id, privately: false) }
        }
    }

    /// Also handles an immediate small download finishing before startup has
    /// loaded older receipts. Never replace the old list with a partial one. Returns whether the list is on disk.
    func persistReceipt(_ receipt: DownloadReceipt) async throws -> Bool {
        if !receiptsLoaded { await withCheckedContinuation { receiptWaiters.append($0) } }
        guard records[receipt.id] != nil else { throw CancellationError() }
        remember(receipt)
        return !(await writer.flush()).contains(.receipts)
    }
    /// The file is saved, but the list of finished downloads is not on disk yet. Its folder stays until it is: after
    /// a restart it says that this file is there already, and nothing is saved twice.
    func discardOnceListed(_ id: UUID) {
        Task { [weak self] in
            for pause in [5.0, 30, 300] {
                do { try await Task.sleep(for: .seconds(pause)) } catch { return }
                guard let self, records[id] == nil else { return }
                if !(await writer.flush()).contains(.receipts) { _ = await writer.discard(id, privately: false); return }
            }
        }
    }

    func remember(_ receipt: DownloadReceipt) {
        receipts.removeAll { $0.id == receipt.id }
        receipts.insert(receipt, at: 0)
        if receipts.count > 300 { receipts.removeLast(receipts.count - 300) }
        saveReceipts()
    }

    func saveReceipts() {
        guard receiptsLoaded else { receiptsDirty = true; return }
        receiptsDirty = false
        writer.saveReceipts(receipts)
    }

    /// One more finished public download.
    func count(_ item: DownloadItem) {
        statistics.add(item.received, category: item.category)
        writer.saveStatistics(statistics)
    }
    func resetStatistics() {
        statistics = DownloadStatistics()
        writer.saveStatistics(statistics)
    }
}
