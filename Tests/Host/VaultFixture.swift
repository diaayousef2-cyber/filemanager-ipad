// Writes a private library with one of everything, and says what it holds. The copy in
// Tests/Fixtures/Library-2.3 was written by the code of version 2.3 (commit a72749a, this same file):
// what the owner's iPad has on its disk. `VaultChecks <seed> <cases> write <folder>` writes one with
// the present code, for the Windows recovery tool (Tests/Recovery/app_library_tests.py).
import Foundation

struct FixtureEnd: Error {}

struct FixtureContents: Codable {
    struct Entry: Codable, Equatable { var sha256: String?; var deleted = false; var note: String?; var thumbnail: String? }
    /// By path from the top of the library; folders have no digest.
    var main: [String: Entry] = [:], second: [String: Entry] = [:]
    /// Files of the public area at the time, by path.
    var documents: [String: String] = [:]
    var albums: [String] = [], groups: [String] = [], positions = 0, ordered = 0, browser: [String: String] = [:]
    /// Saved pages of the private browser's reading list: title, then address and "article" or "page".
    var reading: [String: [String]]?
    var passcode = "2468", secondPasscode = "80241"
}

enum LibraryFixture {
    static func bytes(_ count: Int, _ seed: Int) -> Data { Data((0..<count).map { UInt8(truncatingIfNeeded: ($0 &* 31) ^ ($0 >> 7) &+ seed) }) }
    static func entries(_ store: VaultStore) async throws -> [String: FixtureContents.Entry] {
        let records = Dictionary(uniqueKeysWithValues: try await store.records().map { ($0.id, $0) })
        func path(_ item: LibraryItem) -> String { (item.parent.flatMap { records[$0] }.map { path($0) + "/" } ?? "") + item.name }
        var result: [String: FixtureContents.Entry] = [:]
        for item in records.values {
            var entry = FixtureContents.Entry(deleted: item.trashed != nil, note: item.annotation?.note, thumbnail: item.thumbnail?.encoded().base64EncodedString())
            if !item.folder {
                let reader = try await store.reader(for: item.id)
                entry.sha256 = try Checksum.digests([.sha256], length: reader.size) { try reader.read(offset: $0, count: $1) }[.sha256]
                await store.release(reader)
            }
            result[path(item)] = entry
        }
        return result
    }

    static func write(to destination: URL, large: Bool) async throws {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: destination.path),
              (try? fm.destinationOfSymbolicLink(atPath: destination.path)) == nil else {
            throw CocoaError(.fileWriteFileExists)
        }
        let parent = destination.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        // Never empty a path supplied on the command line. Publish this invocation's complete
        // synthetic library only; a destination that appeared during the run stays untouched.
        let base = parent.appendingPathComponent(".fm-" + UUID().uuidString.prefix(8), isDirectory: true)
        try fm.createDirectory(at: base, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: base) }
        let documents = base.appendingPathComponent("Documents", isDirectory: true)
        try fm.createDirectory(at: documents, withIntermediateDirectories: true)
        let store = VaultStore(root: base.appendingPathComponent("Library", isDirectory: true), keys: MemoryDeviceKeyStore(), transferRoot: base.appendingPathComponent("Support", isDirectory: true))
        var contents = FixtureContents()
        try await store.setup(passcode: contents.passcode)
        try await store.setSecondPasscode(contents.secondPasscode)

        // Names, dates, deep folders, empty and larger files.
        let trips = try await store.createFolder(name: "Trips", parent: nil), year = try await store.createFolder(name: "Été 2024", parent: trips.id)
        let work = try await store.createFolder(name: "Work", parent: nil)
        let note = try await store.importData(Data("first version".utf8), name: "Notes \u{732B}.txt", parent: nil)
        let photo = try await store.importData(bytes(3_000, 1), name: "IMG_1.HEIC", parent: year.id)
        let clip = try await store.importData(bytes(9_000, 2), name: "clip.mov", parent: trips.id)
        let empty = try await store.importData(Data(), name: "empty.bin", parent: work.id)
        let doomed = try await store.importData(bytes(500, 3), name: "gone for good.bin", parent: nil)
        let old = try await store.importData(bytes(700, 4), name: "deleted.pdf", parent: work.id)
        if large { _ = try await store.importData(bytes(3 * 1_048_576 + 4_321, 5), name: "large.bin", parent: work.id) }
        VaultLedger.compactionFloor = 1
        await store.lock() // A snapshot of all this, and the empty one before it.
        VaultLedger.compactionFloor = 4 * 1_048_576
        try await store.unlock(passcode: contents.passcode)

        // Changes that stay in the journal.
        try await store.saveText(note.id, text: "second version")
        try await store.rename(photo.id, name: "Sunset.HEIC")
        try await store.moveToTrash([old.id])
        try await store.deletePermanently([doomed.id])
        try await store.setThumbnail(clip.id, choice: ThumbnailChoice(mode: .live, start: 1, end: 3.5, frames: 12, crop: ThumbnailCrop(x: 0.25, y: 0, width: 0.5, height: 1)))
        try await store.setThumbnail(photo.id, choice: .still(at: 0))
        let session = try await store.metadataSession()
        try await store.setAnnotation(clip.id, value: ItemAnnotation(note: "At the lake", alwaysLoop: ABLoop(start: 1, end: 2)), session: session)
        try await store.setAnnotation(trips.id, value: ItemAnnotation(note: "All of them", folderArtwork: AlbumCover(source: PlaylistReference(item: photo.id))), session: session)

        // The documents beside the files.
        try await store.savePlaylists([FileAlbum(name: "Favourites of 2024", entries: [PlaylistReference(item: photo.id), PlaylistReference(item: clip.id)]), FileAlbum(name: "Empty")])
        var book = ResumeBook()
        _ = book.record(key: clip.id.uuidString, name: "clip.mov", position: 90, duration: 600, now: Date(timeIntervalSinceReferenceDate: 780_000_000))
        try await store.saveResumeBook(book)
        try await store.saveFolderOrders(["": [work.id.uuidString, trips.id.uuidString], trips.id.uuidString: [clip.id.uuidString]])
        for part in VaultBrowserPart.allCases { try await store.saveBrowserState(Data(("{\"part\":\"" + part.rawValue + "\"}").utf8), part: part) }
        try await store.saveDownloadSettings(Data("{\"folder\":null}".utf8))

        // The reading list: an article with a picture, a whole page, one deleted, one that waits.
        var shelf = ReadingShelf()
        func page(_ title: String, _ address: String, body: Data, kind: ReadingEntry.Kind, pictures: [(type: String, data: Data)] = []) async throws -> UUID {
            var entry = try shelf.add(address: address, title: title, date: Date(timeIntervalSinceReferenceDate: 780_000_000))
            entry.kind = kind; entry.byline = "Ana"
            let id = entry.id, picture = "fm-saved://" + id.uuidString.lowercased() + "/0"
            let body = Data(String(decoding: body, as: UTF8.self).replacingOccurrences(of: "PICTURE", with: picture).utf8)
            let packet = try ReadingPacket(entry: entry, body: body, text: title, pictures: pictures, thumbnail: nil)
            try await store.publishReading(packet, session: session)
            shelf.update(id) { $0 = packet.entry }
            return id
        }
        _ = try await page("Why is the sky blue? \u{732B}", "https://example.com/sky?a=1&b=2", body: Data("<p>Light &amp; air</p><img src=\"PICTURE\" alt=\"\">".utf8), kind: .article, pictures: [("image/png", bytes(900, 8))])
        _ = try await page("Whole page", "https://example.com/whole", body: Data("%PDF-1.4 whole".utf8), kind: .page)
        contents.reading = ["Why is the sky blue? \u{732B}": ["https://example.com/sky?a=1&b=2", "article"], "Whole page": ["https://example.com/whole", "page"]]
        let gone = try await page("Deleted", "https://example.com/deleted", body: Data("<p>x</p>".utf8), kind: .article)
        _ = shelf.remove([gone])
        _ = try shelf.add(address: "https://example.com/later", title: "Later")
        try await store.saveReadingList(JSONEncoder().encode(shelf), session: session)

        // A transfer in each direction, stopped where only the app can finish it.
        for (name, seed) in [("Incoming/one.txt", 6), ("Incoming/two.bin", 7)] {
            let url = documents.appendingPathComponent(name)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes(400, seed).write(to: url)
        }
        contents.main = try await entries(store)
        let into = try await store.planIntoVault(["Incoming"], publicRoot: documents, parent: work.id, copy: false, destination: "Work")
        do { _ = try await store.runCrossing(into, publicRoot: documents, progress: { _ in }) { if $0 == "commit" { throw FixtureEnd() } } } catch is FixtureEnd {}
        let out = try await store.planIntoPublic([empty.id, note.id], folder: "", copy: true, destination: "My Files")
        do { _ = try await store.runCrossing(out, publicRoot: documents, progress: { _ in }) { if $0 == "rename" { throw FixtureEnd() } } } catch is FixtureEnd {}
        guard await store.crossings().count == 2 else { throw FMError.invalidData }

        contents.albums = try await store.playlists().map(\.name)
        contents.positions = 1; contents.ordered = try await store.checkedFolderOrders().count
        for (part, data) in try await store.browserState() { contents.browser[part.rawValue] = String(decoding: data, as: UTF8.self) }
        await store.lock()
        try await store.unlock(passcode: contents.secondPasscode)
        let box = try await store.createFolder(name: "Box", parent: nil)
        _ = try await store.importData(Data("milk".utf8), name: "groceries.txt", parent: box.id)
        contents.second = try await entries(store)
        await store.lock()

        if let walk = fm.enumerator(atPath: documents.path) {
            for case let path as String in walk where walk.fileAttributes?[.type] as? FileAttributeType == .typeRegular {
                contents.documents[path.replacingOccurrences(of: "\\", with: "/")] = try Checksum.digests(of: documents.appendingPathComponent(path), kinds: [.sha256])[.sha256]
            }
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        try encoder.encode(contents).write(to: base.appendingPathComponent("contents.json"))
        try fm.moveItem(at: base, to: destination)
    }
}
