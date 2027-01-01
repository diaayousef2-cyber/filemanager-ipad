import Foundation
import XCTest
@testable import FileManagerCore

final class ReadingListTests: XCTestCase {
    private let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("reading-" + UUID().uuidString)
    private var ownsScratch = false
    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        ownsScratch = true
    }
    override func tearDownWithError() throws {
        guard ownsScratch else { return }
        ownsScratch = false
        try FileManager.default.removeItem(at: scratch)
    }

    private func packet(_ entry: ReadingEntry, _ text: String = "Some words", pictures: Int = 2) throws -> ReadingPacket {
        var entry = entry; entry.kind = .article
        return try ReadingPacket(entry: entry, body: Data(("<p>" + text + "</p>").utf8), text: text, pictures: (0..<pictures).map { ("image/png", Data(repeating: UInt8($0), count: 1_000 + $0)) }, thumbnail: Data([1, 2, 3]))
    }

    func testTheListKeepsPlacesAndMarks() throws {
        var shelf = ReadingShelf()
        let a = try shelf.add(address: "https://www.one.com/story/", title: " One\nstory "), b = try shelf.add(address: "https://two.com/", title: "")
        XCTAssertEqual(shelf.entries.map(\.title), ["two.com", "One story"])
        XCTAssertThrowsError(try shelf.add(address: "file:///etc", title: "x"))
        XCTAssertTrue(shelf.stop(a.id, at: 0.4)); XCTAssertFalse(shelf.stop(a.id, at: 0.401), "A hair's breadth is not worth a write")
        XCTAssertTrue(shelf.stop(a.id, at: 1)); XCTAssertEqual(shelf.unread, 1)
        let again = try shelf.add(address: "http://one.com/story", title: "Other")
        XCTAssertEqual(again.id, a.id); XCTAssertEqual(again.position, 0); XCTAssertEqual(shelf.entries.map(\.id), [a.id, b.id]); XCTAssertEqual(shelf.unread, 2)
        shelf.stop(a.id, at: .nan); XCTAssertEqual(shelf[a.id]?.position, 0)
        // Delete and Undo.
        let c = try shelf.add(address: "https://three.com/", title: "Three"), before = shelf.entries
        let gone = shelf.remove([a.id, c.id])
        XCTAssertEqual(shelf.entries.map(\.id), [b.id]); XCTAssertEqual(shelf.discarded, [a.id, c.id])
        var saved = try JSONDecoder().decode(ReadingShelf.self, from: JSONEncoder().encode(shelf))
        XCTAssertEqual(saved, shelf)
        saved.adopt([gone[0].entry]); XCTAssertEqual(saved.entries.count, 1, "Something deleted never comes back by itself")
        shelf.restore(gone); XCTAssertEqual(shelf.entries, before); XCTAssertTrue(shelf.discarded.isEmpty)
        // The app ended between writing a page and writing the list: the page is there, and the list learns it.
        shelf.update(b.id) { $0.position = 0.3 }
        let whole = try packet(b).entry
        shelf.adopt([whole])
        XCTAssertEqual(shelf[b.id]?.saved, true); XCTAssertEqual(shelf[b.id]?.bytes, whole.bytes); XCTAssertEqual(shelf[b.id]?.position, 0.3); XCTAssertNil(shelf[b.id]?.failure)
        XCTAssertEqual(shelf.entries.map(\.id), before.map(\.id))
        shelf.restore(gone); XCTAssertEqual(shelf.entries.count, 3)
    }

    func testOneDamagedRecordNeverCostsTheOthers() throws {
        var shelf = ReadingShelf()
        for number in 0..<20 { _ = try shelf.add(address: "https://site\(number).com/", title: "Page \(number)") }
        var random = SystemRandomNumberGenerator()
        for _ in 0..<200 {
            var root = try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(shelf)) as? [String: Any])
            var entries = try XCTUnwrap(root["entries"] as? [Any])
            let hurt = Int.random(in: 0..<20, using: &random)
            switch Int.random(in: 0...3, using: &random) {
            case 0: entries[hurt] = "nothing"
            case 1: var entry = entries[hurt] as! [String: Any]; entry["address"] = "javascript:1"; entries[hurt] = entry
            case 2: var entry = entries[hurt] as! [String: Any]; entry["id"] = 4; entries[hurt] = entry
            default: var entry = entries[hurt] as! [String: Any]; entry["position"] = "far"; entry["pictures"] = 9; entry["kind"] = "film"; entries[hurt] = entry
            }
            root["entries"] = entries
            let read = try JSONDecoder().decode(ReadingShelf.self, from: JSONSerialization.data(withJSONObject: root))
            XCTAssertGreaterThanOrEqual(read.entries.count, 19)
            XCTAssertTrue(shelf.entries.enumerated().allSatisfy { index, entry in index == hurt || read[entry.id] == entry })
        }
    }

    func testPicturesAreFoundAndReplacedInReadersHTML() {
        let html = #"<p>1 &lt; 2 <img src="https://a.com/x.png?a=1&amp;b=2" alt="an <img src='no'> in words > here" width="20"></p><IMG alt="src=" src='https://a.com/y.jpg'><img alt="none"><imgx src="https://a.com/z"><p title="<img src=q>">é</p>"#
        XCTAssertEqual(ReadingPictures.addresses(in: html), ["https://a.com/x.png?a=1&b=2", "https://a.com/y.jpg"])
        let changed = ReadingPictures.replace(in: html) { $0.hasSuffix("jpg") ? nil : "fm-saved://1/\"0" }
        XCTAssertEqual(changed, #"<p>1 &lt; 2 <img src="fm-saved://1/&quot;0" alt="an <img src='no'> in words > here" width="20"></p><imgx src="https://a.com/z"><p title="<img src=q>">é</p>"#)
        // Any text at all: nothing outside of a picture changes, and it always ends.
        let pieces = ["<img", " src=", "\"", "'", ">", "<", "https://a/b", "é", "&amp;", " ", "alt=", "/"]
        var random = SystemRandomNumberGenerator()
        for _ in 0..<5_000 {
            let text = (0..<Int.random(in: 0...14, using: &random)).map { _ in pieces.randomElement(using: &random)! }.joined()
            if !text.contains("<img") { XCTAssertEqual(ReadingPictures.replace(in: text) { _ in nil }, text) }
            XCTAssertTrue(ReadingPictures.addresses(in: ReadingPictures.replace(in: text) { _ in nil }).isEmpty, text)
        }
    }

    func testAPublicPageIsThereWholeOrNotAtAll() async throws {
        let root = scratch.appendingPathComponent("List"), store = PublicReadingStore(root: root)
        let empty = try await store.list(); XCTAssertNil(empty.data)
        var shelf = ReadingShelf()
        let first = try shelf.add(address: "https://one.com/", title: "One"), second = try shelf.add(address: "https://two.com/", title: "Two")
        let saved = try packet(first)
        try await store.publish(saved); try await store.publish(packet(second))
        XCTAssertEqual(saved.entry.bytes, Int64(saved.files.filter { $0.key != "entry" }.reduce(0) { $0 + $1.value.count }))
        try await store.saveList(JSONEncoder().encode(shelf))
        // Saved again: the new one takes its place, nothing of the old one stays.
        try await store.publish(packet(first, "New words", pictures: 0))
        let text = try await store.file(first.id, ReadingPacket.textFile); XCTAssertEqual(text, Data("New words".utf8))
        do { _ = try await store.file(first.id, "p0"); XCTFail("A picture of the old copy is left") } catch {}
        do { _ = try await store.file(first.id, "../List.json"); XCTFail("Left its folder") } catch {}
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasSuffix(".new") })
        // The list is lost, one page is damaged and a save was interrupted: the rest comes back.
        try Data("{".utf8).write(to: root.appendingPathComponent(second.id.uuidString.lowercased()).appendingPathComponent("entry"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".half.new"), withIntermediateDirectories: false)
        let next = PublicReadingStore(root: root)
        _ = try await next.list()
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".half.new").path))
        let pages = try await next.pages(), found = try await next.entries(of: pages)
        XCTAssertEqual(pages, [first.id, second.id]); XCTAssertEqual(found.map(\.id), [first.id])
        try await next.setListAside()
        let aside = try await next.list(); XCTAssertNil(aside.data)
        try await next.remove(pages); try await next.remove(pages)
        let left = try await next.pages(); XCTAssertTrue(left.isEmpty)
    }

    func testThePrivateListIsSealedKeptApartAndPartOfBackups() async throws {
        let vault = VaultStore(root: scratch.appendingPathComponent("private"), keys: MemoryDeviceKeyStore())
        let main = try await vault.setupSession(passcode: "2468")
        try await vault.setSecondPasscode("9876")
        let store = VaultReadingStore(vault: vault, session: main)
        var shelf = ReadingShelf()
        let entry = try shelf.add(address: "https://secret-site.com/", title: "Secret words"), other = try shelf.add(address: "https://other.com/", title: "Other")
        try await store.publish(packet(entry, "Secret words")); try await store.publish(packet(other))
        try await store.saveList(JSONEncoder().encode(shelf))
        // Nothing readable on the disk.
        let folder = vault.root.appendingPathComponent("reading").appendingPathComponent(entry.id.uuidString.lowercased())
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
            let data = try Data(contentsOf: folder.appendingPathComponent(name))
            XCTAssertNil(data.range(of: Data("ecret".utf8))); XCTAssertNil(data.range(of: Data(repeating: 1, count: 40)))
        }
        // One file cannot stand in for another.
        let body = try Data(contentsOf: folder.appendingPathComponent("body")), text = try Data(contentsOf: folder.appendingPathComponent("text"))
        try body.write(to: folder.appendingPathComponent("text"))
        do { _ = try await store.file(entry.id, "text"); XCTFail("Took the body for the text") } catch {}
        try text.write(to: folder.appendingPathComponent("text"))

        // The second library has a list of its own, and an old unlock reaches neither.
        await vault.lock()
        do { _ = try await store.file(entry.id, "body"); XCTFail("Read while locked") } catch FMError.locked {}
        let second = VaultReadingStore(vault: vault, session: try await vault.unlockSession(passcode: "9876"))
        let none = try await second.list(), nothing = try await second.pages(); XCTAssertNil(none.data); XCTAssertTrue(nothing.isEmpty)
        do { try await store.publish(packet(entry)); XCTFail("Saved into the other library") } catch FMError.locked {}
        let hidden = ReadingEntry(address: "https://second.com/", title: "Second")
        try await second.publish(packet(hidden))
        await vault.lock()

        // A backup carries both, whole; a page damaged since is left out and named.
        let again = try await vault.unlockSession(passcode: "2468"), opened = VaultReadingStore(vault: vault, session: again)
        let list = try await opened.list(); XCTAssertEqual(try JSONDecoder().decode(ReadingShelf.self, from: XCTUnwrap(list.data)), shelf)
        let hurt = vault.root.appendingPathComponent("reading").appendingPathComponent(other.id.uuidString.lowercased()).appendingPathComponent("p1")
        var bytes = try Data(contentsOf: hurt); bytes[30] ^= 1; try bytes.write(to: hurt)
        let place = scratch.appendingPathComponent("Backups"); try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        let backup = try await vault.backup(into: place, session: again)
        XCTAssertEqual(backup.damaged, ["Saved web pages (1)"])
        await vault.lock()
        let restored = VaultStore(root: scratch.appendingPathComponent("restored"), keys: MemoryDeviceKeyStore())
        let (report, session) = try await restored.restoreSession(from: backup.folder, passcode: "2468")
        XCTAssertFalse(report.incomplete)
        let copy = VaultReadingStore(vault: restored, session: session), pages = try await copy.pages(), words = try await copy.file(entry.id, "text"), picture = try await copy.file(entry.id, "p1")
        XCTAssertEqual(pages, [entry.id]); XCTAssertEqual(words, Data("Secret words".utf8)); XCTAssertEqual(picture.count, 1_001)
        await restored.lock()
        let spare = VaultReadingStore(vault: restored, session: try await restored.unlockSession(passcode: "9876")), theirs = try await spare.pages()
        XCTAssertEqual(theirs, [hidden.id])
        await restored.lock()
    }
}
