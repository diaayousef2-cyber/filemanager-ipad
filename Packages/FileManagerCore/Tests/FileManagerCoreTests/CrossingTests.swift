import XCTest
@testable import FileManagerCore

/// Crossings between the public area and the private library survive being killed anywhere.
final class CrossingTests: XCTestCase {
    func testPrivateMoveRepairsDamagedCheckpointAndVerifiesBeforeDeleting() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("CrossingIntegrity-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let publicRoot = base.appendingPathComponent("Public"), root = base.appendingPathComponent("Private")
        let transfers = base.appendingPathComponent("Transfers")
        let fm = FileManager.default
        try fm.createDirectory(at: publicRoot, withIntermediateDirectories: true)
        let keys = MemoryDeviceKeyStore()
        let vault = VaultStore(root: root, keys: keys, transferRoot: transfers)
        try await vault.setup(passcode: "2468")
        let bytes = Data(repeating: 0x7A, count: 2 * CryptoReader.chunkSize + 13)
        let item = try await vault.importData(bytes, name: "large.bin", parent: nil)
        let id = try await vault.planIntoPublic([item.id], folder: "", copy: false, destination: "Public")
        let old = VaultStore.checkpointChunks
        VaultStore.checkpointChunks = 1
        defer { VaultStore.checkpointChunks = old }
        // The first checkpoint returns, then the next chunk interrupts the move.
        final class Counter: @unchecked Sendable {
            let lock = NSLock(); var chunks = 0
            func hit(_ point: String) throws {
                if point == "chunk", lock.withLock({ chunks += 1; return chunks == 2 }) { throw SimulatedCrash() }
            }
        }
        let counter = Counter()
        do {
            _ = try await vault.runCrossing(id, publicRoot: publicRoot, progress: { _ in }) { try counter.hit($0) }
            XCTFail("Expected interruption")
        } catch is SimulatedCrash {}
        let partial = try XCTUnwrap(fm.enumerator(at: transfers, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL }.first { $0.lastPathComponent == "0.part" })
        let handle = try FileHandle(forWritingTo: partial)
        try handle.seek(toOffset: 0); try handle.write(contentsOf: Data([0])); try handle.close()
        await vault.lock()
        try await vault.unlock(passcode: "2468")
        do {
            _ = try await vault.runCrossing(id, publicRoot: publicRoot, progress: { _ in }) {
                if $0 == "removeVault" { throw SimulatedCrash() }
            }
            XCTFail("Expected interruption before deleting the source")
        } catch is SimulatedCrash {}
        let destination = publicRoot.appendingPathComponent("large.bin")
        XCTAssertEqual(try Data(contentsOf: destination), bytes, "resume must repair the damaged prefix")
        let original = try FileSystemSupport.Stamp(destination)
        let altered = try FileHandle(forWritingTo: destination)
        try altered.seek(toOffset: 0); try altered.write(contentsOf: Data([0])); try altered.close()
        try fm.setAttributes([.modificationDate: original.modified], ofItemAtPath: destination.path)
        // Byte count and inode remain the same, and a resumed move must authenticate
        // the destination, never delete its only good source based on metadata alone.
        let result = try await vault.runCrossing(id, publicRoot: publicRoot)
        XCTAssertFalse(result.failures.isEmpty)
        let remaining = try await vault.reader(for: item.id)
        XCTAssertEqual(try remaining.all(), bytes)
        await vault.release(remaining); await vault.lock()
    }

    func testCompleteDecryptedDraftSurvivesPrivateSourceReplacementOnResumeOrCancel() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("CrossingSalvage-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let publicRoot = base.appendingPathComponent("Public"), root = base.appendingPathComponent("Private")
        try FileManager.default.createDirectory(at: publicRoot, withIntermediateDirectories: true)
        let vault = VaultStore(root: root, keys: MemoryDeviceKeyStore(), transferRoot: base.appendingPathComponent("Transfers"))
        try await vault.setup(passcode: "2468")
        for cancel in [false, true] {
            let name = cancel ? "cancel.txt" : "resume.txt"
            let item = try await vault.createText(name: name, text: "old revision", parent: nil)
            let id = try await vault.planIntoPublic([item.id], folder: "", copy: false, destination: "Public")
            do {
                _ = try await vault.runCrossing(id, publicRoot: publicRoot, progress: { _ in }) {
                    if $0 == "publishing" { throw SimulatedCrash() }
                }
                XCTFail("Expected interruption after creating the complete draft")
            } catch is SimulatedCrash {}
            try await vault.saveText(item.id, text: "new revision")
            await vault.lock(); try await vault.unlock(passcode: "2468")
            if cancel { try await vault.cancelCrossing(id, publicRoot: publicRoot) }
            else {
                let result = try await vault.runCrossing(id, publicRoot: publicRoot)
                XCTAssertFalse(result.failures.isEmpty, "The changed private original is explicitly retained")
            }
            XCTAssertEqual(try Data(contentsOf: publicRoot.appendingPathComponent(name)), Data("old revision".utf8))
            let reader = try await vault.reader(for: item.id)
            XCTAssertEqual(try reader.all(), Data("new revision".utf8))
            await vault.release(reader)
        }
        await vault.lock()
    }

    func testCrossingRequiresObservedMetadataAndFollowsRenamedArtwork() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("CrossingMetadata-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        try await CrossingFuzz.metadataIntegrity(base: base)
    }

    func testPublicMoveDoesNotRetireChangedSameStampSource() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("CrossingPublic-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        try await CrossingFuzz.sourceIntegrity(base: base)
    }

    func testTamperedDecryptedCopyAndMoveReportDurableFailure() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("CrossingDestination-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        try await CrossingFuzz.destinationIntegrity(base: base)
    }

    func testResumedMoveKeepsPrivateOriginalWhenOnlyPublicMetadataChanged() async throws {
        let fm = FileManager.default, base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: base) }
        let publicRoot = base.appendingPathComponent("Public")
        try fm.createDirectory(at: publicRoot, withIntermediateDirectories: true)
        let vault = VaultStore(root: base.appendingPathComponent("Private"), keys: MemoryDeviceKeyStore())
        var session = try await vault.setupSession(passcode: "2468")
        let payload = Data("the media bytes never changed".utf8)
        for (name, replaceNote) in [("description.mp4", true), ("art.mp4", false)] {
            let source = try await vault.importData(payload, name: name, parent: nil)
            let note = ItemAnnotation(note: "original description", alwaysLoop: ABLoop(start: 0.25, end: 1.5))
            let thumbnail = ThumbnailChoice(mode: .still, start: 1)
            try await vault.setAnnotation(source.id, value: note, session: session)
            _ = try await vault.setThumbnail(source.id, choice: thumbnail)
            let id = try await vault.planIntoPublic([source.id], folder: "", copy: false, destination: "Public")
            do {
                _ = try await vault.runCrossing(id, publicRoot: publicRoot, progress: { _ in }) {
                    if $0 == "removeVault" { throw CancellationError() }
                }
                XCTFail("The move ignored cancellation before source retirement.")
            } catch is CancellationError {}
            await vault.lock()
            let destination = publicRoot.appendingPathComponent(name)
            let stamp = try FileSystemSupport.Stamp(destination)
            if replaceNote {
                try ItemAttributes.set(ItemAttributes.annotation, ItemAnnotation(note: "new public edit").encoded(privateMode: false, kind: .video), at: destination.path)
            } else { try ItemAttributes.set(ItemAttributes.thumbnail, nil, at: destination.path) }
            XCTAssertEqual(try FileSystemSupport.Stamp(destination).modified, stamp.modified)
            XCTAssertEqual(try Data(contentsOf: destination), payload)
            session = try await vault.unlockSession(passcode: "2468")
            let finished = try await vault.runCrossing(id, publicRoot: publicRoot)
            XCTAssertEqual(finished.failures.map(\.name), [name])
            let retained = try await vault.item(source.id)
            XCTAssertEqual(retained.annotation, note)
            XCTAssertEqual(retained.thumbnail, thumbnail)
            if replaceNote { XCTAssertEqual(try ItemAttributes.strictAnnotation(at: destination.path)?.note, "new public edit") }
            else { XCTAssertNil(try ItemAttributes.strictGet(ItemAttributes.thumbnail, at: destination.path)) }
        }
        await vault.lock()
    }

    func testKilledCrossingsResumeWithoutLossOrDuplicates() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("Crossing-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let problems = await CrossingFuzz.run(base: base, seed: 0xC2055_2026, rounds: 40)
        XCTAssert(problems.isEmpty, problems.prefix(20).joined(separator: "\n"))
    }
}
