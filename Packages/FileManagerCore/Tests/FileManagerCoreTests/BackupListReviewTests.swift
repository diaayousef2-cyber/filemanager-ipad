import Foundation
import XCTest
@testable import FileManagerCore

/// An omission is a choice about this copy, not permission to discard anything from the library.
final class BackupListReviewTests: XCTestCase {
    private let fm = FileManager.default

    private func setup(_ folder: URL) async throws -> (VaultStore, UUID, URL) {
        let vault = VaultStore(root: folder.appendingPathComponent("Library"), keys: MemoryDeviceKeyStore())
        let backups = folder.appendingPathComponent("Backups")
        try fm.createDirectory(at: backups, withIntermediateDirectories: true)
        return (vault, try await vault.setupSession(passcode: "2468"), backups)
    }

    private func review(_ vault: VaultStore, _ parent: URL, _ session: UUID, previous: VaultStore.BackupListReview? = nil) async throws -> VaultStore.BackupListReview {
        do {
            _ = try await vault.backup(into: parent, session: session, skipping: previous) { _, _ in XCTFail("Must ask before copying media") }
            XCTFail("An incomplete backup was published without current consent")
            throw FMError.invalidData
        } catch let result as VaultStore.BackupListReview { return result }
    }

    func testOneConsentNamesAllListsAndRestoringItsCopyWarnsWithoutReplacingSource() async throws {
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: folder) }
        let (vault, token, backups) = try await setup(folder)
        let kept = try await vault.createText(name: "Kept.txt", text: "still here", parent: nil)
        try await vault.saveResumeBook(ResumeBook())
        try await vault.saveBrowserState(Data("[]".utf8), part: .history, session: token)
        let sound = try await vault.backup(into: backups, session: token)
        XCTAssertTrue(sound.skippedLists.isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: sound.folder.appendingPathComponent("Index/backup-omissions.dat").path))
        let positions = vault.root.appendingPathComponent("resume.dat")
        let history = vault.root.appendingPathComponent("browser-history.dat")
        let corrupt = Data([0, 1, 2])
        try corrupt.write(to: positions); try fm.removeItem(at: history)
        let approval = try await review(vault, backups, token)
        XCTAssertEqual(approval.lists, ["playback positions", "browser history"])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: backups.path), [sound.folder.lastPathComponent])
        let result = try await vault.backup(into: backups, session: token, skipping: approval)
        XCTAssertEqual(result.skippedLists, approval.lists); XCTAssertTrue(result.damaged.isEmpty)
        let index = result.folder.appendingPathComponent("Index")
        XCTAssertFalse(fm.fileExists(atPath: index.appendingPathComponent("resume.dat").path))
        let receipt = try Data(contentsOf: index.appendingPathComponent("backup-omissions.dat"))
        XCTAssertNil(receipt.range(of: Data("resume.dat".utf8)))
        XCTAssertEqual(try Data(contentsOf: positions), corrupt)
        let target = VaultStore(root: folder.appendingPathComponent("New"), keys: MemoryDeviceKeyStore())
        let restored = try await target.restore(from: result.folder, passcode: "2468")
        XCTAssertTrue(restored.incomplete); XCTAssertEqual(restored.lists, approval.lists)
        let item = try await target.item(kept.id)
        XCTAssertEqual(item.name, "Kept.txt")
        XCTAssertFalse(fm.fileExists(atPath: target.root.appendingPathComponent("backup-omissions.dat").path))
        let staged = try await vault.prepareReplacement(from: result.folder, passcode: "2468", session: token)
        XCTAssertTrue(staged.report.incomplete); XCTAssertEqual(staged.report.lists, approval.lists)
        await target.lock(); await vault.lock()
    }

    func testConsentCannotSkipAChangedListOrCrossAnUnlockAndRepairsAreIncluded() async throws {
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: folder) }
        let (vault, token, backups) = try await setup(folder)
        try await vault.saveResumeBook(ResumeBook())
        let url = vault.root.appendingPathComponent("resume.dat")
        let valid = try Data(contentsOf: url)
        try Data([1]).write(to: url)
        let first = try await review(vault, backups, token)
        try Data([2, 3, 4]).write(to: url)
        let second = try await review(vault, backups, token, previous: first)
        XCTAssertEqual(first.lists, second.lists); XCTAssertTrue(try fm.contentsOfDirectory(atPath: backups.path).isEmpty)
        try valid.write(to: url)
        let healthy = try await vault.backup(into: backups, session: token, skipping: second)
        XCTAssertTrue(healthy.skippedLists.isEmpty)
        XCTAssertEqual(try Data(contentsOf: healthy.folder.appendingPathComponent("Index/resume.dat")), valid)
        await vault.lock()
        let next = try await vault.unlockSession(passcode: "2468")
        do {
            _ = try await vault.backup(into: backups, session: next, skipping: second)
            XCTFail("A different unlock reused an old decision")
        } catch let error as FMError { XCTAssertEqual(error, .locked) }
        await vault.lock()
    }

    func testBothLibrariesAreReviewedIndependentlyBeforeFilesAndStoredSeparately() async throws {
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: folder) }
        let (vault, main, backups) = try await setup(folder)
        try await vault.setSecondPasscode("1357", session: main)
        _ = try await vault.createText(name: "A.txt", text: "data", parent: nil)
        try await vault.saveResumeBook(ResumeBook())
        await vault.lock()
        _ = try await vault.unlockSession(passcode: "1357")
        try await vault.saveResumeBook(ResumeBook())
        await vault.lock()
        let reopened = try await vault.unlockSession(passcode: "2468")
        let names = try fm.subpathsOfDirectory(atPath: vault.root.path).filter { ($0 as NSString).lastPathComponent == "resume.dat" }
        XCTAssertEqual(names.count, 2)
        for name in names { try Data([3, 2, 1]).write(to: vault.root.appendingPathComponent(name)) }
        let all = try await review(vault, backups, reopened)
        XCTAssertEqual(all.lists, ["playback positions", "playback positions (second library)"])
        let copy = try await vault.backup(into: backups, session: reopened, skipping: all)
        let candidate = try await vault.prepareReplacement(from: copy.folder, passcode: "2468", session: reopened)
        XCTAssertEqual(candidate.report.secondLists, ["playback positions"])
        let other = VaultStore(root: folder.appendingPathComponent("Fresh"), keys: MemoryDeviceKeyStore())
        let fresh = try await other.restore(from: copy.folder, passcode: "2468")
        XCTAssertEqual(fresh.lists, ["playback positions"]); XCTAssertTrue(fresh.secondLists.isEmpty)
        await other.lock(); await vault.lock()
    }

    func testStaleWriterCannotQuarantineAnExternallyRepairedList() async throws {
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: folder) }
        let (vault, token, _) = try await setup(folder)
        let good = Data("the owner's recovered state".utf8)
        try await vault.saveBrowserState(good, part: .history, session: token)
        let url = vault.root.appendingPathComponent("browser-history.dat")
        let saved = try Data(contentsOf: url)
        try Data([0, 1]).write(to: url)
        let unreadable = try await vault.browserState()
        XCTAssertNil(unreadable[.history])
        try saved.write(to: url, options: .atomic)
        do {
            try await vault.saveBrowserState(Data("obsolete".utf8), part: .history, session: token)
            XCTFail("Stale writer moved the repaired owner data out of the active library")
        } catch let error as FMError { XCTAssertEqual(error, .conflict) }
        XCTAssertEqual(try Data(contentsOf: url), saved)
        let actual = try await vault.browserState()
        XCTAssertEqual(actual[.history], good)
        await vault.lock()
    }

    func testNotARegularFileIsAnErrorNotARequestToSkip() async throws {
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: folder) }
        let (vault, token, backups) = try await setup(folder)
        try fm.createDirectory(at: vault.root.appendingPathComponent("resume.dat"), withIntermediateDirectories: false)
        do {
            _ = try await vault.backup(into: backups, session: token)
            XCTFail("An unreadable source was silently lost")
        } catch is VaultStore.BackupListReview { XCTFail("Not a damaged regular list") }
        catch { XCTAssertFalse(error is CancellationError) }
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: backups.path).isEmpty)
        await vault.lock()
    }
}

