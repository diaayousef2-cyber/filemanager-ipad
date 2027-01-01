import XCTest
import Foundation
import CryptoKit
@testable import FileManagerCore

final class WorkspaceTests: XCTestCase {
    func testPrivacyUsesElapsedTimeAndExactBoundary() {
        XCTAssertEqual(PrivacyTimeout(minutes: 45).rawValue, 2_700); XCTAssertEqual(PrivacyTimeout(minutes: 45).title, "45 Minutes")
        XCTAssertEqual(PrivacyTimeout(minutes: 0), .minute); XCTAssertEqual(PrivacyTimeout(minutes: 99_999).rawValue, 86_400)
        XCTAssertNil(PrivacyTimeout(rawValue: -5)); XCTAssertNil(PrivacyTimeout(rawValue: 86_401))
        for timeout in PrivacyTimeout.allCases + [PrivacyTimeout(minutes: 45)] {
            XCTAssertTrue(timeout.expired(since: 100, now: 99))
            XCTAssertTrue(timeout.expired(since: .nan, now: 200))
            if timeout == .never { XCTAssertFalse(timeout.expired(since: 0, now: 1e12)) }
            else {
                let interval = Double(timeout.rawValue)
                XCTAssertTrue(timeout.expired(since: 100, now: 100 + interval))
                if interval > 0 { XCTAssertFalse(timeout.expired(since: 100, now: 100 + interval - 0.001)) }
            }
        }
    }
    func testFineScrubBandsAndContinuousMovement() {
        XCTAssertEqual([0.0,59,60,119,120,179,180,300].map(PrecisionScrub.rate), [1,1,0.25,0.25,0.05,0.05,0.01,0.01])
        let coarse = PrecisionScrub.advance(position: 50, delta: 10, width: 100, duration: 100, rate: 1)
        let fine = PrecisionScrub.advance(position: coarse, delta: 10, width: 100, duration: 100, rate: 0.01)
        XCTAssertEqual(coarse, 60); XCTAssertEqual(fine, 60.1, accuracy: 0.000001)
        XCTAssertEqual(PrecisionScrub.advance(position: fine, delta: 0, width: 100, duration: 100, rate: 1), fine)
    }
    func testScrubAndQueuePropertiesWithRandomInputs() {
        var seed: UInt64 = 0xBEEFF022
        func random() -> UInt64 { seed = seed &* 6364136223846793005 &+ 1; return seed }
        for _ in 0..<50_000 {
            let duration = Double(random() % 1_000_000 + 1), width = Double(random() % 2000 + 1)
            let position = Double(random() % 1_000_000), delta = Double(Int64(bitPattern: random())) / 1e12
            let result = PrecisionScrub.advance(position: position, delta: delta, width: width, duration: duration, rate: PrecisionScrub.rate(verticalDistance: Double(random() % 300)))
            XCTAssertTrue(result.isFinite); XCTAssertGreaterThanOrEqual(result, 0); XCTAssertLessThanOrEqual(result, duration)
            let count = Int(random() % 100 + 1), current = Int(random() % UInt64(count)), direction = random() % 2 == 0 ? 1 : -1
            let repeatMode = PlaybackRepeat.allCases[Int(random() % 4)]
            if let next = PlaybackNavigator.next(current: current, count: count, direction: direction, automatic: true, repeatMode: repeatMode, shuffle: true, entropy: random()) {
                XCTAssertTrue((0..<count).contains(next))
                if repeatMode.staysOnItem { XCTAssertEqual(next, current) } else if count > 1 { XCTAssertNotEqual(next, current) }
            }
        }
        for value in [Double.nan, .infinity, -.infinity] { XCTAssertEqual(PrecisionScrub.advance(position: value, delta: 1, width: 100, duration: 100, rate: 1), 0) }
        XCTAssertNil(PlaybackNavigator.next(current: 2, count: 3, direction: 1, automatic: true, repeatMode: .off, shuffle: false, entropy: 0))
        XCTAssertEqual(PlaybackNavigator.next(current: 2, count: 3, direction: 1, automatic: true, repeatMode: .all, shuffle: false, entropy: 0), 0)
        XCTAssertEqual(PlaybackNavigator.next(current: 1, count: 3, direction: 1, automatic: false, repeatMode: .one, shuffle: false, entropy: 0), 2)
    }
    func testInvalidVideoEditsAreRejected() throws {
        let original = VideoEdits(); try original.validate(duration: 60)
        var edits = original; edits.cropX = 0.5; XCTAssertThrowsError(try edits.validate(duration: 60))
        edits = original; edits.trimStart = 30; edits.trimEnd = 10; XCTAssertThrowsError(try edits.validate(duration: 60))
        edits = original; edits.speed = 0; XCTAssertThrowsError(try edits.validate(duration: 60))
        edits = original; edits.contrast = .nan; XCTAssertThrowsError(try edits.validate(duration: 60))
        edits = original; edits.quarterTurns = -1; XCTAssertThrowsError(try edits.validate(duration: 60))
        edits = original; edits.cropWidth = 0.5; edits.cropX = 0.5; edits.trimStart = 1; edits.trimEnd = 59; try edits.validate(duration: 60)
        XCTAssertThrowsError(try original.validate(duration: .infinity))
    }
    func testWorkspaceCiphertextRequiresAuthenticationAndSurvivesLock() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = VaultStore(root: root, keys: MemoryDeviceKeyStore()), password = "2468"
        try await vault.setup(passcode: password)
        let draft = Data("unsaved private draft and playhead".utf8)
        let sealed = try await vault.sealWorkspace(draft)
        XCTAssertNotEqual(sealed, draft); XCTAssertNil(String(data: sealed, encoding: .utf8)?.range(of: "private draft"))
        await vault.lock()
        do { _ = try await vault.openWorkspace(sealed); XCTFail("Opened workspace while locked") } catch {}
        try await vault.unlock(passcode: password)
        let restored = try await vault.openWorkspace(sealed); XCTAssertEqual(restored, draft)
        var altered = sealed; altered[altered.count - 1] ^= 1
        do { _ = try await vault.openWorkspace(altered); XCTFail("Accepted tampered workspace") } catch {}
        // Nothing but the catalog and its copy, snapshot, journal and the second library's folder.
        let files = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertEqual(Set(files.filter { $0.hasSuffix(".dat") }), ["catalog.dat", ".catalog-copy.dat", "inventory.dat", "journal.dat"])
        XCTAssertEqual(files.filter { UUID(uuidString: $0) != nil }.count, 1)
        for file in files where file.hasSuffix(".dat") {
            XCTAssertNil(try Data(contentsOf: root.appendingPathComponent(file)).range(of: Data("private draft".utf8)))
        }
        await vault.lock()
    }
    func testMemoryGeneratedMediaLargerThanNoteLimit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = VaultStore(root: root, keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "2468")
        let media = Data(repeating: 0xAB, count: 8 * 1_048_576 + 19)
        try await vault.importData(media, name: "generated.gif", parent: nil)
        let item = try await vault.list(parent: nil)[0], reader = try await vault.reader(for: item.id)
        XCTAssertEqual(try reader.all(limit: media.count), media)
        await vault.release(reader); await vault.lock()
    }
    func testCancelledEmptyEncryptionNeverPublishes() async throws {
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: output) }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try CryptoReader.write(data: Data(), to: output, master: SymmetricKey(size: .bits256))
        }
        do { try await task.value; XCTFail("Published cancelled encryption") } catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }
}
