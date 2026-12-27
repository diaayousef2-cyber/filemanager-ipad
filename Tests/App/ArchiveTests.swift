import XCTest
import LibArchive
import FileManagerCore
@testable import FileManager

final class ArchiveTests: XCTestCase {
    func testArchiveMemberSearchMatchesWholePathsAndStopsCancelledWork() async throws {
        let members = ["Café/a.txt", "Folder/b.txt", "other/CafÉ.jpg"].map { ArchiveMember(path: $0, size: 1, folder: false) }
        XCTAssertEqual(try ArchiveView.Contents.matches(members, " cafe "), [0, 2])
        XCTAssertEqual(try ArchiveView.Contents.matches(members, " folder/b "), [1])
        XCTAssertEqual(try ArchiveView.Contents.matches(members, "missing"), [])
        let cancelled = Task { () throws -> [Int] in
            withUnsafeCurrentTask { $0?.cancel() }
            return try ArchiveView.Contents.matches(members, "a")
        }
        do { _ = try await cancelled.value; XCTFail("A superseded archive search still ran") }
        catch { XCTAssertTrue(error is CancellationError) }
    }
    func testArchiveParserSecurityBaseline() { XCTAssertGreaterThanOrEqual(LibArchive.versionNumber, 3_008_011) }
    func testStoredZIPExtractKeepsBothNamesAndRejectsTraversalAndCorruption() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent("input.zip"), output = root.appendingPathComponent("output")
        try zip([("folder/note.txt", Data("hello".utf8))]).write(to: input)
        try ArchiveEngine.extract(url: input, destination: output)
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("folder/note.txt")), Data("hello".utf8))
        try zip([("../escape.txt", Data([1]))]).write(to: input)
        XCTAssertThrowsError(try ArchiveEngine.extract(url: input, destination: root.appendingPathComponent("rejected")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("rejected").path))
        // Two names that are one on this disk are both kept, "./" in front of names is dropped, and a Mac's extras stay out.
        let both = root.appendingPathComponent("both")
        try zip([("same.txt", Data([1])), ("SAME.TXT", Data([2])), ("./a/b.txt", Data([3])), ("__MACOSX/._same.txt", Data([4]))]).write(to: input)
        try ArchiveEngine.extract(url: input, destination: both)
        XCTAssertEqual(try Data(contentsOf: both.appendingPathComponent("same.txt")), Data([1]))
        XCTAssertEqual(try Data(contentsOf: both.appendingPathComponent("SAME (1).TXT")), Data([2]))
        XCTAssertEqual(try Data(contentsOf: both.appendingPathComponent("a/b.txt")), Data([3]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: both.appendingPathComponent("__MACOSX").path))
        let file = OpenFile(entry: ExplorerEntry(id: "z", name: "input.zip", kind: .archive, size: 0, modified: Date()), url: input)
        XCTAssertEqual(try ArchiveEngine.contents(file).members?.map(\.path), ["same.txt", "SAME.TXT", "./a/b.txt"])
        var corrupt = zip([("bad.txt", Data("hello".utf8))]); corrupt[30 + "bad.txt".utf8.count] ^= 1
        try corrupt.write(to: input)
        XCTAssertThrowsError(try ArchiveEngine.extract(url: input, destination: root.appendingPathComponent("corrupt")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("corrupt").path))
    }
    /// 7z as it is usually packed goes to iPadOS' own library.
    func testSevenZipOpens() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent("a.7z"), output = root.appendingPathComponent("a")
        try XCTUnwrap(Data(base64Encoded: "N3q8ryccAAMPWLAkjQEAAAAAAAAjAAAAAAAAADI7C6wAAABSUAqE+ZuygCGpadYn4D4GWl8EjVPUBLo5VwUJwVUk3p24cVkxYKGf+W9Jc/LI6oy6GospaSGA/jODZq9GbeyeiYoLg/A8DomOP+1f556Q2Rz/MvSy4DlRstIUFbTFcbrbBuN5mp+7OMGwAKyTC6oGGQMSCBVbm8hI8DIu/i2gh8jwpODSUeuNZ1aSsk2ExfGGMd9qYlvCeS3Z9zxzunR0B9g8qVYiJKFm+FqEXzBn0vZLSS5/IOvb+BAOlHh3xz9r77TNleJv9kRuBs8LghrL23rwV42Y/5DAPubBEkF17gMolusT+6cozK8s1fQJy/dAqYiaR79L//3yHuAAAIEzB64P1TJ35sclR1cF4TPpwuSXBR+zEWcs+0a4eXQFO89wyJu6nfx1N1OEAKWBwmM/tOYtwI/rECbYeGrttsA0SVJ9T6hzqN75Kwv9UqwkuDMGMLF5CgOGUj4Xp4soSqR/eEP4eb5y9QIZJhnWMI3JLfI8bc47CXDACQbSKlWctXs8zJ6B4f/uZyAAFwaA/wEJgI4ABwsBAAEjAwEBBV0AAIAADIDmCgHre2NQAAA=")).write(to: input)
        try ArchiveEngine.extract(url: input, destination: output)
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("Ordner/Übung.txt")).count, 240)
    }
    @MainActor func testPrivateExtractionRejectsIncompletePublicationAndKeepsTheSourceArchive() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root); await model.start(); try await model.openTestVault()
        let bytes = zip([("one/two/three/four/five/six/note.txt", Data("keep".utf8))])
        let original = try await model.vault.importData(bytes, name: "Work.zip", parent: nil)
        // A perfectly ordinary ZIP: only the destination is too deep to represent every child.
        var parent: UUID?
        for _ in 0..<(Inventory.maximumDepth - 3) {
            parent = try await model.vault.createFolder(name: "folder", parent: parent).id
        }
        let job = try XCTUnwrap(model.extract(AppModel.entry(original), into: .vaultFolder(parent)))
        await job.finished()
        let shown = try await model.vault.list(parent: parent)
        XCTAssertEqual(shown.map(\.name), ["Unfinished extraction - Work"], "Keep recoverable children, but never as the finished Work folder")
        XCTAssertNil(model.history.lastUndo(privateLibrary: true))
        let session = try await model.vault.metadataSession()
        let reader = try await model.vault.reader(for: original.id, session: session)
        XCTAssertEqual(try reader.all(limit: 64 * 1024), bytes)
        await model.vault.release(reader)
        // The exact same input really does publish at a depth with room for the complete result.
        let retry = try XCTUnwrap(model.extract(AppModel.entry(original), into: .vaultFolder(nil)))
        await retry.finished()
        var items = try await model.vault.list(parent: nil)
        for name in ["Work", "one", "two", "three", "four", "five", "six"] {
            let current = try XCTUnwrap(items.first { $0.name == name })
            items = try await model.vault.list(parent: current.id)
        }
        let note = try XCTUnwrap(items.first { $0.name == "note.txt" })
        let contents = try await model.vault.reader(for: note.id, session: session)
        XCTAssertEqual(try contents.all(limit: 128), Data("keep".utf8))
        await model.vault.release(contents)
    }

    @MainActor func testExpiredExtractionSessionLeavesAnIdentifiableRootAndItsBytes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root)
        let token = try await model.vault.setupSession(passcode: "2468")
        do {
            _ = try await model.publishPrivateExtraction(named: "Work", parent: nil, session: token) { pending, _ in
                _ = try await model.vault.importData(Data([37]), name: "first.txt", parent: pending.id, session: token)
                await model.vault.lock() // Last imported child succeeded, but final publication hasn't run.
            }
            XCTFail("A locked extraction was presented as complete")
        } catch { XCTAssertEqual(error as? FMError, .locked) }
        let reopened = try await model.vault.unlockSession(passcode: "2468")
        let roots = try await model.vault.list(parent: nil, session: reopened)
        XCTAssertEqual(roots.map(\.name), ["Unfinished extraction - Work"])
        let candidate = try XCTUnwrap(roots.first)
        let children = try await model.vault.list(parent: candidate.id, session: reopened)
        let first = try XCTUnwrap(children.first { $0.name == "first.txt" })
        let kept = try await model.vault.reader(for: first.id, session: reopened)
        XCTAssertEqual(try kept.all(limit: 16), Data([37]))
        await model.vault.release(kept)
    }

    @MainActor func testExtractionNeverReclaimsARenamedRootOrOverwritesACompetingFinalName() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root)
        let token = try await model.vault.setupSession(passcode: "2468")
        let other = try await model.vault.createFolder(name: "Work", parent: nil, session: token)
        do {
            _ = try await model.publishPrivateExtraction(named: "Work", parent: nil, session: token) { pending, _ in
                try await model.vault.rename(pending.id, name: "Keep my edits", session: token)
                _ = try await model.vault.importData(Data([51]), name: "my-note.txt", parent: pending.id, session: token)
            }
            XCTFail("An extraction reclaimed a renamed root")
        } catch { XCTAssertEqual(error as? FMError, .conflict) }
        let retained = try await model.vault.list(parent: nil, session: token)
        let renamed = try XCTUnwrap(retained.first { $0.name == "Keep my edits" })
        let notes = try await model.vault.list(parent: renamed.id, session: token)
        XCTAssertEqual(notes.map(\.name), ["my-note.txt"])
        let ours = try await model.publishPrivateExtraction(named: "Work", parent: nil, session: token) { _, _ in }
        XCTAssertEqual(ours.item.name, "Work (1)"); XCTAssertNotEqual(ours.id, other.id)
        let original = try await model.vault.item(other.id)
        XCTAssertEqual(original.name, "Work"); XCTAssertNil(original.trashed)
    }

    /// Minimal stored ZIP producer, independent of the extraction implementation.
    private func zip(_ entries: [(String, Data)]) -> Data {
        var body = Data(), central = Data()
        func u16(_ value: Int, _ data: inout Data) { var little = UInt16(value).littleEndian; withUnsafeBytes(of: &little) { data.append(contentsOf: $0) } }
        func u32(_ value: UInt32, _ data: inout Data) { var little = value.littleEndian; withUnsafeBytes(of: &little) { data.append(contentsOf: $0) } }
        func crc(_ data: Data) -> UInt32 { var value: UInt32 = 0xFFFFFFFF; for byte in data { value ^= UInt32(byte); for _ in 0..<8 { value = (value >> 1) ^ (value & 1 == 0 ? 0 : 0xEDB88320) } }; return value ^ 0xFFFFFFFF }
        for (path, payload) in entries {
            let name = Data(path.utf8), offset = body.count, checksum = crc(payload)
            u32(0x04034b50, &body); u16(20, &body); u16(0x800, &body); u16(0, &body); u16(0, &body); u16(0, &body)
            u32(checksum, &body); u32(UInt32(payload.count), &body); u32(UInt32(payload.count), &body); u16(name.count, &body); u16(0, &body); body.append(name); body.append(payload)
            u32(0x02014b50, &central); u16(20, &central); u16(20, &central); u16(0x800, &central); u16(0, &central); u16(0, &central); u16(0, &central)
            u32(checksum, &central); u32(UInt32(payload.count), &central); u32(UInt32(payload.count), &central); u16(name.count, &central)
            for _ in 0..<4 { u16(0, &central) }; u32(0, &central); u32(UInt32(offset), &central); central.append(name)
        }
        let offset = body.count; body.append(central); u32(0x06054b50, &body); u16(0, &body); u16(0, &body); u16(entries.count, &body); u16(entries.count, &body); u32(UInt32(central.count), &body); u32(UInt32(offset), &body); u16(0, &body)
        return body
    }
}
