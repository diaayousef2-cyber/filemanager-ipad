import Foundation
import FileManagerCore

extension AppModel {
    /// Reads every private file once, to find damage while a backup still has the file. A job like any other: it shows how
    /// far it is, can be cancelled, and names what it found.
    func checkEveryFile() -> FileJob {
        let session = privateAlbumSession
        // Light: it only reads, so imports need not wait for it.
        return startJob("Checking every file", symbol: "checkmark.shield", weight: .light) { job in
            let damaged = try await self.vault.verifyFiles(session: session) { done, total, files, count in
                job.report(CrossingProgress(bytesDone: done, bytesTotal: total, itemsDone: files, itemsTotal: count))
            }
            job.flushProgress()
            for item in damaged { job.fail(ItemFailure(name: item.name, message: "Damaged. Restore it from a backup.")) }
            self.announce(job, damaged.isEmpty ? "Every file is sound" : "Checked " + Format.count(job.total, "file"), symbol: "checkmark.shield.fill", undo: nil)
        }
    }
}
