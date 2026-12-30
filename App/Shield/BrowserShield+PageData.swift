import Foundation
import FileManagerCore

// The part of the compiled lists that WebKit does not keep (`ShieldPageData`), saved beside it: written once when the lists
// changed, read at each start in place of all the lists. The private browser takes the public one's and writes nothing.

extension BrowserShield {
    private var pageDataURL: URL { directory.appendingPathComponent("Page Data.bin") }

    func savedPageData(_ key: String) async -> ShieldPageData? {
        guard !volatile else { return nil }
        let file = pageDataURL
        return try? await BackgroundWork.run { ShieldPageData(file: try BoundedIO.read(file, limit: 64 * 1_048_576), key: key) }
    }

    func savePageData(_ data: ShieldPageData, key: String) {
        guard !volatile, savedKey != key else { return }
        savedKey = key
        let file = pageDataURL
        Task {
            let written: Void? = try? await BackgroundWork.run(priority: .utility) {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.file(key: key).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            }
            // Not written: the lists are read again next time, and it is tried again then.
            if written == nil, savedKey == key { savedKey = "" }
        }
    }
}
