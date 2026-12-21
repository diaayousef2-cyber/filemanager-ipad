import XCTest
import FileManagerCore
@testable import FileManager

@MainActor final class ThumbnailContextTests: XCTestCase {
    private func identity(_ value: UInt64 = 1) throws -> PublicFileIdentity {
        try XCTUnwrap(PublicFileIdentity(attributes: [.systemNumber: NSNumber(value: 1),
            .systemFileNumber: NSNumber(value: value), .creationDate: Date(timeIntervalSince1970: 100),
            .type: FileAttributeType.typeRegular]))
    }

    func testCoverCacheDoesNotShareLookupsOrMissesAcrossLibraryRoots() async throws {
        let locator = FolderCoverSourceLocator(), id = try identity(), revision = UUID()
        let a = URL(fileURLWithPath: "/public-a"), b = URL(fileURLWithPath: "/public-b")
        async let first = locator.find(id, root: a, revision: revision) { _ in [:] }
        async let second = locator.find(id, root: b, revision: revision) { _ in [id: "new/folder/movie.mov"] }
        let (missing, moved) = await (first, second)
        XCTAssertNil(missing); XCTAssertEqual(moved, "new/folder/movie.mov")
        let hit = await locator.find(id, root: b, revision: revision) { _ in XCTFail("cached hit must not scan"); return [:] }
        let miss = await locator.find(id, root: a, revision: revision) { _ in XCTFail("cached miss must not scan"); return [:] }
        XCTAssertEqual(hit, moved); XCTAssertNil(miss)
    }

    func testHiddenLastCoverCancelsActiveWalkAndDoesNotPoisonTheNextRequest() async throws {
        let locator = FolderCoverSourceLocator(), id = try identity(), root = URL(fileURLWithPath: "/public")
        let rev = UUID(), started = expectation(description: "tree walk started"), cancelled = expectation(description: "walk cancelled")
        let request = Task { await locator.find(id, root: root, revision: rev) { _ in
            started.fulfill()
            do { try await Task.sleep(for: .seconds(60)) }
            catch { cancelled.fulfill(); throw error }
            return [:]
        } }
        await fulfillment(of: [started], timeout: 3)
        request.cancel()
        let value = await request.value
        XCTAssertNil(value)
        await fulfillment(of: [cancelled], timeout: 3)
        let fresh = await locator.find(id, root: root, revision: rev) { _ in [id: "found.jpg"] }
        XCTAssertEqual(fresh, "found.jpg")
    }

    func testConcurrentCoversShareOneWalkAndErrorsAreNotCached() async throws {
        let locator = FolderCoverSourceLocator(), a = try identity(1), b = try identity(2)
        let rev = UUID(), root = URL(fileURLWithPath: "/public"), scans = ScanCounter()
        let scan: FolderCoverSourceLocator.Scan = { ids in
            await scans.increment()
            XCTAssertEqual(ids, Set([a, b]))
            return [a: "a.mov", b: "b.jpg"]
        }
        async let ar = locator.find(a, root: root, revision: rev, scan: scan)
        async let br = locator.find(b, root: root, revision: rev, scan: scan)
        let (af, bf) = await (ar, br)
        let count = await scans.count
        XCTAssertEqual(af, "a.mov"); XCTAssertEqual(bf, "b.jpg"); XCTAssertEqual(count, 1)
        let newRev = UUID()
        let unavailable = await locator.find(a, root: root, revision: newRev) { _ in throw CocoaError(.fileReadNoPermission) }
        let available = await locator.find(a, root: root, revision: newRev) { _ in [a: "a.mov"] }
        XCTAssertNil(unavailable); XCTAssertEqual(available, af)
    }
}

private actor ScanCounter {
    private(set) var count = 0
    func increment() { count += 1 }
}
