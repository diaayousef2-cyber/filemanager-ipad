import Foundation
import FileManagerCore

/// What happens to the saved file when its download leaves the list.
enum DownloadRemoval: String, Codable, CaseIterable, Identifiable, Sendable {
    case ask, delete, keep
    var id: Self { self }
    var title: String { switch self { case .ask: "Ask Every Time"; case .delete: "Delete File Too"; case .keep: "Keep File" } }
}

/// A finished download that left the list together with its file, for Undo.
struct RemovedDownload: Sendable, Equatable {
    var item: DownloadItem
    var receipt: DownloadReceipt?
    static func == (a: Self, b: Self) -> Bool { a.item == b.item && a.receipt?.path == b.receipt?.path }
}

/// What to do about a wish to remove downloads: at most one question.
enum RemovalPlan: Equatable {
    /// Done at once; saved files go too when `files`.
    case remove(files: Bool)
    /// What is there of so many unfinished files will be gone.
    case askUnfinished(Int)
    /// So many files were saved: with them or without.
    case askFiles(Int, unfinished: Int)

    /// - Parameter careful: also asks before parts of unfinished downloads go, as for several at once.
    static func decide(finished: Int, unfinished: Int, setting: DownloadRemoval, careful: Bool) -> RemovalPlan {
        if finished > 0, setting == .ask { return .askFiles(finished, unfinished: unfinished) }
        if unfinished > 0, careful { return .askUnfinished(unfinished) }
        return .remove(files: finished > 0 && setting == .delete)
    }
}

extension DownloadCenter {
    func removalPlan(_ ids: [UUID], careful: Bool) -> RemovalPlan {
        let items = ids.compactMap { index[$0]?.item }
        return .decide(finished: items.filter { $0.state == .completed && $0.location != nil }.count,
                       unfinished: items.filter { $0.state != .completed && $0.received > 0 }.count, setting: settings.whenRemoving, careful: careful)
    }
    /// Takes downloads off the list. With `files`, what they saved goes to Recently Deleted (`fileRemover`).
    func remove(_ ids: [UUID], files: Bool) {
        let saved = files ? removed(ids) : []
        remove(ids)
        if !saved.isEmpty { fileRemover?(saved) }
    }
    /// The finished ones among them, as they are on the list now.
    func removed(_ ids: [UUID]) -> [RemovedDownload] {
        ids.compactMap { id in
            guard let item = index[id]?.item, item.state == .completed, item.location != nil else { return nil }
            var receipt = receipts.first { $0.id == id }
            if receipt == nil, !item.isPrivate, let proof = item.outputIdentity, case .publicPath(let path)? = item.location {
                receipt = DownloadReceipt(id: id, name: item.name, path: path, date: item.finished ?? item.created, size: item.received,
                                          source: item.source, identity: proof, page: item.page, verified: item.verified)
            }
            return RemovedDownload(item: item, receipt: receipt)
        }
    }
    /// Undo: they are on the list again.
    func putBack(_ removed: [RemovedDownload]) {
        let back = removed.filter { index[$0.item.id] == nil }
        insert(back.map(\.item))
        let known = Set(receipts.map(\.id)), notes = back.compactMap(\.receipt).filter { !known.contains($0.id) }
        guard !notes.isEmpty else { return }
        receipts = Array((notes + receipts).sorted { $0.date > $1.date }.prefix(300))
        saveReceipts()
    }
}
