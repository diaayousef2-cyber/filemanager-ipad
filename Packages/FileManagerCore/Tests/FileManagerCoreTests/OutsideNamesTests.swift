import Foundation
import XCTest
@testable import FileManagerCore

/// Files that other apps and computers put into the library, passcodes of older versions, and what was deleted before
/// its folder: none of it may disappear.
final class OutsideNamesTests: XCTestCase {
    private var scratch: URL!
    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("OutsideNames-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }
    private func write(_ text: String, _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func testTheNearestAcceptedName() {
        for (name, nearest) in [("R.E.M.", "R.E.M"), ("12:30 notes ", "12_30 notes"), ("a\\b", "a_b"), ("...", "Item"), ("", "Item"), ("Plan.txt", "Plan.txt")] {
            XCTAssertEqual(FileNaming.accepted(name), nearest)
            XCTAssertNoThrow(try PathPolicy.filename(FileNaming.accepted(name)))
        }
        // Longer than a name may be here, and still a film afterwards.
        let long = FileNaming.accepted(String(repeating: "\u{645}", count: 200) + " .mp4")
        XCTAssertEqual((long as NSString).pathExtension, "mp4"); XCTAssertLessThanOrEqual(long.utf8.count, 255); XCTAssertGreaterThan(long.utf8.count, 240)
        XCTAssertNoThrow(try PathPolicy.filename(FileNaming.accepted(String(repeating: "\u{645}", count: 300))))
        for path in ["", "/a", "a/", "a//b", "../a", "a/..", "a/./b", "a\u{7}b"] { XCTAssertThrowsError(try PathPolicy.existing(path), path) }
        for path in ["R.E.M./Out of Time./1.mp3", "12:30", "a\\b "] { 
            XCTAssertNoThrow(try PathPolicy.existing(path))
            XCTAssertThrowsError(try PathPolicy.validate(path))
        }
    }

    // Windows has no such names.
    #if !os(Windows)
    func testNamesFromOtherAppsAreShownOpenedMovedDeletedAndRestored() async throws {
        let store = PublicStore(root: scratch.appendingPathComponent("Public"), trash: scratch.appendingPathComponent("Trash"))
        try await store.prepare()
        try write("one", store.root.appendingPathComponent("Projects/R.E.M./Out of Time./1: Radio Song.mp3"))
        let song = "Projects/R.E.M./Out of Time./1: Radio Song.mp3"
        let listed = try await store.list("Projects").map(\.name)
        let inside = try await store.list("Projects/R.E.M./Out of Time.").map(\.path)
        XCTAssertEqual(listed, ["R.E.M."]); XCTAssertEqual(inside, [song])
        let all = try await store.allFiles().map(\.path)
        let found = try await store.search("radio").map(\.path)
        let folders = try await store.folders(in: "Projects").map(\.path)
        XCTAssertEqual(all, [song]); XCTAssertEqual(found, [song]); XCTAssertEqual(folders, ["Projects/R.E.M."])
        XCTAssertEqual(try Data(contentsOf: store.fileURL(song)), Data("one".utf8))
        // A move gives the nearest name of this app; taking it back brings the old one.
        let moved = try await store.transferPublication(song, to: "Downloads", copy: false)
        XCTAssertEqual(moved.path, "Downloads/1_ Radio Song.mp3")
        let back = try await store.transferPublication(moved.path, to: "Projects/R.E.M./Out of Time.", copy: false, named: "1: Radio Song.mp3")
        XCTAssertEqual(back.identity, moved.identity)
        // Deleted and restored, the folder is whole.
        let trashed = try await store.moveToTrash(["Projects/R.E.M."])
        let waiting = try await store.trashedItems().map(\.name)
        XCTAssertEqual(waiting, ["R.E.M."])
        let restored = try await store.restoreFromTrash(trashed)
        XCTAssertEqual(restored, ["Projects/R.E.M"])
        let whole = try await store.allFiles()
        XCTAssertEqual(whole.count, 1); XCTAssertEqual(try Data(contentsOf: store.fileURL(whole[0].path)), Data("one".utf8))
        let copy = try await store.transfer(restored, to: "Pictures", copy: true)
        XCTAssertEqual(copy, ["Pictures/R.E.M"])
    }

    func testImportsAndTransfersTakeSuchNamesAlong() async throws {
        let store = PublicStore(root: scratch.appendingPathComponent("Public"), trash: scratch.appendingPathComponent("Trash"))
        try await store.prepare()
        let source = scratch.appendingPathComponent("Drive/Vol. 1.")
        try write("page", source.appendingPathComponent("Ch. 1./p:1.txt"))
        let imported = try await store.importFile(source, in: "Documents")
        XCTAssertEqual(imported, "Documents/Vol. 1")
        let files = try await store.allFiles()
        XCTAssertEqual(files.count, 1, "Nothing of an imported folder may be invisible")

        let vault = VaultStore(root: scratch.appendingPathComponent("Private"), keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "2468")
        let single = scratch.appendingPathComponent("Drive/End.")
        try write("end", single)
        let result = try await vault.importFiles([single], parent: nil)
        XCTAssertEqual(result.items.map(\.name), ["End"]); XCTAssertTrue(result.failures.isEmpty)
        let id = try await vault.planIntoVault(["Documents/Vol. 1"], publicRoot: store.root, parent: nil, copy: false, destination: "Private Library")
        let crossing = try await vault.runCrossing(id, publicRoot: store.root)
        XCTAssertTrue(crossing.failures.isEmpty)
        let names = Set(try await vault.records().map(\.name))
        XCTAssertEqual(names, ["End", "Vol. 1", "Ch. 1", "p_1.txt"])
        let left = try await store.list("Documents")
        XCTAssertTrue(left.isEmpty, "The whole folder moved")
        // And out again, into a folder another app named.
        try FileManager.default.createDirectory(at: store.root.appendingPathComponent("R.E.M."), withIntermediateDirectories: false)
        let out = try await vault.planIntoPublic([result.items[0].id], folder: "R.E.M.", copy: false, destination: "R.E.M.")
        let returned = try await vault.runCrossing(out, publicRoot: store.root)
        XCTAssertTrue(returned.failures.isEmpty)
        XCTAssertEqual(try Data(contentsOf: store.fileURL("R.E.M./End")), Data("end".utf8))
    }
    #endif

    func testDeletingAFolderForGoodKeepsWhatWasDeletedBefore() async throws {
        let vault = VaultStore(root: scratch.appendingPathComponent("Private"), keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "2468")
        let folder = try await vault.createFolder(name: "Trip", parent: nil), inner = try await vault.createFolder(name: "Day 1", parent: folder.id)
        let early = try await vault.importData(Data("early".utf8), name: "early.txt", parent: inner.id)
        let late = try await vault.importData(Data("late".utf8), name: "late.txt", parent: inner.id)
        try await vault.moveToTrash([early.id])
        try await vault.moveToTrash([folder.id])
        let date = try await vault.item(folder.id).trashed, session = try await vault.metadataSession()
        // Recently Deleted lists both; only the folder is chosen.
        try await vault.deleteFromTrash([folder.id], expectedDeleted: [folder.id: XCTUnwrap(date)], session: session)
        let remaining = try await vault.trashedItems().map(\.id)
        XCTAssertEqual(remaining, [early.id])
        let gone = try await vault.records().map(\.id)
        XCTAssertFalse(gone.contains(late.id))
        await vault.lock(); try await vault.unlock(passcode: "2468")
        let restored = try await vault.restoreFromTrash([early.id])
        XCTAssertEqual(restored.map(\.parent), [nil])
        let reader = try await vault.reader(for: early.id)
        XCTAssertEqual(try reader.all(), Data("early".utf8)); await vault.release(reader)
        // Emptying everything takes a nested one along.
        try await vault.moveToTrash([early.id]); try await vault.emptyTrash()
        let all = try await vault.records()
        XCTAssertTrue(all.isEmpty)
    }

    func testAFolderThatMovedOutLeavesNoEmptyOneBehind() async throws {
        let vault = VaultStore(root: scratch.appendingPathComponent("Private"), keys: MemoryDeviceKeyStore()), root = scratch.appendingPathComponent("Public")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try await vault.setup(passcode: "2468")
        let folder = try await vault.createFolder(name: "Trip", parent: nil)
        let old = try await vault.importData(Data("old".utf8), name: "old.txt", parent: folder.id)
        _ = try await vault.importData(Data("kept".utf8), name: "kept.txt", parent: folder.id)
        try await vault.moveToTrash([old.id])
        let id = try await vault.planIntoPublic([folder.id], folder: "", copy: false, destination: "My Files")
        let result = try await vault.runCrossing(id, publicRoot: root)
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Trip/kept.txt")), Data("kept".utf8))
        let left = try await vault.records().map(\.id)
        XCTAssertEqual(left, [old.id], "Only the file in Recently Deleted stays")
    }

    /// Version 2.3 allowed up to 16 digits.
    func testALibraryWithASixteenDigitPasscodeStillOpens() async throws {
        let root = scratch.appendingPathComponent("Private"), digits = "8301946275508317"
        let vault = VaultStore(root: root, keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "2468")
        let note = try await vault.importData(Data("old".utf8), name: "old.txt", parent: nil)
        await vault.lock()
        var catalog = try VaultCatalog.read(root)
        let master = try XCTUnwrap(catalog.open("2468"))
        try catalog.setPasscode(digits, master: master)
        try catalog.write(to: root, replacing: true)
        for wrong in ["8301946275508318", "830194627550831", "2468"] {
            do { try await vault.unlock(passcode: wrong); XCTFail("Opened with " + wrong) } catch FMError.wrongPasscode {}
        }
        try await vault.unlock(passcode: digits)
        let reader = try await vault.reader(for: note.id)
        XCTAssertEqual(try reader.all(), Data("old".utf8)); await vault.release(reader)
        do { try await vault.changePasscode(current: digits, new: "83019462"); XCTFail("New passcodes have at most six digits") } catch {}
        try await vault.changePasscode(current: digits, new: "830194")
        await vault.lock(); try await vault.unlock(passcode: "830194")
    }

    /// Half a million files take a while to make: FM_LARGE_LIBRARY=1.
    func testMoreThanHalfAMillionFilesAreListedSearchedAndCounted() async throws {
        guard ProcessInfo.processInfo.environment["FM_LARGE_LIBRARY"] == "1" else { throw XCTSkip("Set FM_LARGE_LIBRARY=1") }
        let store = PublicStore(root: scratch.appendingPathComponent("Public"), trash: scratch.appendingPathComponent("Trash"))
        try await store.prepare()
        let folders = 1_010, perFolder = 1_000
        for folder in 0..<folders {
            let url = store.root.appendingPathComponent("Documents/F\(folder)")
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            for file in 0..<perFolder { _ = FileManager.default.createFile(atPath: url.path + "/\(file).txt", contents: nil) }
        }
        let clock = ContinuousClock(), start = clock.now
        let all = try await store.allFiles().count, listed = clock.now
        let found = try await store.search("999", limit: .max).count, searched = clock.now
        let total = try await store.statistics("Documents"), covers = try store.liveDuplicateArtwork()
        print("LARGE files=\(all) list=\(start.duration(to: listed)) search=\(listed.duration(to: searched))")
        XCTAssertEqual(all, folders * perFolder); XCTAssertEqual(found, folders + 1); XCTAssertEqual(total.files, folders * perFolder); XCTAssertTrue(covers.isEmpty)
    }
}
