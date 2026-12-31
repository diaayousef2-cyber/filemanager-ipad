import Foundation
import XCTest
@testable import FileManagerCore

final class StageOwnershipTests: XCTestCase {
    func testBackupNeverCleansSomeoneElsesFolderOrAnotherActiveExport() throws {
        let fm = FileManager.default, base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: base) }
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        let owner = base.appendingPathComponent(".FileManager-backup-" + UUID().uuidString)
        try fm.createDirectory(at: owner, withIntermediateDirectories: false)
        let note = owner.appendingPathComponent("my own notes")
        try Data([3]).write(to: note)
        let interrupted = base.appendingPathComponent(".FileManager-export-" + UUID().uuidString)
        try fm.createDirectory(at: interrupted, withIntermediateDirectories: false)
        StageOwnership.mark(interrupted)
        let canIdentify = StageOwnership.matches(interrupted)
        let first = try VaultStore.makeStage(".FileManager-export-", in: base)
        defer { VaultStore.dropStage(first) }
        let second = try VaultStore.makeStage(".FileManager-backup-", in: base)
        defer { VaultStore.dropStage(second) }
        XCTAssertEqual(try Data(contentsOf: note), Data([3]))
        XCTAssertTrue(fm.fileExists(atPath: first.path))
        XCTAssertEqual(fm.fileExists(atPath: interrupted.path), !canIdentify)
        let output = base.appendingPathComponent("Finished")
        try VaultStore.finishStage(first, as: output)
        XCTAssertTrue(fm.fileExists(atPath: output.path))
        XCTAssertFalse(StageOwnership.matches(output))
    }

    func testHiddenListAndSearchHideOnlyAppOwnedScratchDirectories() async throws {
        let fm = FileManager.default, base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: base) }
        let root = base.appendingPathComponent("Public")
        let store = PublicStore(root: root, trash: base.appendingPathComponent("Trash"))
        try await store.prepare()
        let owners = ["00000000-0000-0000-0000-000000000000", "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF"].map {
            root.appendingPathComponent(".FileManager-backup-" + $0)
        }
        for owner in owners {
            try fm.createDirectory(at: owner, withIntermediateDirectories: false)
            try Data([1]).write(to: owner.appendingPathComponent("needle.txt"))
        }
        let stage = try VaultStore.makeStage(".FileManager-backup-", in: root)
        defer { VaultStore.dropStage(stage) }
        XCTAssertTrue(PublicStore.isManagedStage(stage))
        XCTAssertTrue(owners.allSatisfy { !PublicStore.isManagedStage($0) })
        try Data([2]).write(to: stage.appendingPathComponent("needle.txt"))
        let names = try await store.list(hidden: true).map(\.name)
        XCTAssertTrue(owners.allSatisfy { names.contains($0.lastPathComponent) })
        XCTAssertFalse(names.contains(stage.lastPathComponent))
        let hits = try await store.search("needle", hidden: true).map(\.path)
        XCTAssertEqual(hits.sorted(), owners.map { $0.lastPathComponent + "/needle.txt" }.sorted())
        // Hidden owner folders are valid destinations, but a live journal/staging directory never is.
        let listed = try await store.folders(in: "", hidden: true).map(\.name)
        let found = try await store.searchFolders(".FileManager-backup-", hidden: true).map(\.name)
        let ordinary = try await store.folders(in: "").map(\.name)
        XCTAssertFalse(listed.contains(stage.lastPathComponent))
        XCTAssertEqual(Set(found), Set(owners.map(\.lastPathComponent)))
        XCTAssertTrue(owners.allSatisfy { listed.contains($0.lastPathComponent) && !ordinary.contains($0.lastPathComponent) })
        // Collision reservation (unlike display) includes every name, without touching the files.
        let reserved = try await store.names(in: "", includingHidden: true)
        XCTAssertTrue(reserved.contains(stage.lastPathComponent)); XCTAssertTrue(owners.allSatisfy { reserved.contains($0.lastPathComponent) })
    }

    func testCancelledStageDoesNotDeleteReplacementAtOriginalName() throws {
        let fm = FileManager.default, base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: base) }
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        let stage = try VaultStore.makeStage(".FileManager-backup-", in: base)
        guard PublishedDownload.identity(at: stage) != nil else {
            VaultStore.dropStage(stage); throw XCTSkip("This filesystem exposes no stable directory identity")
        }
        try fm.moveItem(at: stage, to: base.appendingPathComponent("saved separately"))
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        let note = stage.appendingPathComponent("kept")
        try Data([1, 2]).write(to: note)
        XCTAssertThrowsError(try VaultStore.finishStage(stage, as: base.appendingPathComponent("Backup")))
        VaultStore.dropStage(stage)
        XCTAssertEqual(try Data(contentsOf: note), Data([1, 2]))
    }
}
