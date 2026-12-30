import Foundation
import XCTest
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
@testable import FileManagerCore

final class ThumbnailScopesTests: XCTestCase {
    func testIdenticalSlotInThreeLibrariesNeverLeaksCountsOrClearsSiblings() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ThumbnailStore(root: root), slot = ThumbnailSlot(item: "same", slot: "128", variant: "v1")
        let first = SymmetricKey(size: .bits256), second = SymmetricKey(size: .bits256)
        let spaces: [ThumbnailSpace] = [.shared, .sealed(ThumbnailSealer(master: first)), .sealed(ThumbnailSealer(master: second))]
        let data = [Data([1]), Data(repeating: 2, count: 512), Data(repeating: 3, count: 1_050)]
        for space in spaces { XCTAssertEqual(try store.size(in: space.namespace), 0) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        for (i, space) in spaces.enumerated() { store.write([data[i]], key: slot, in: space) }
        let sizes = try spaces.map { try store.size(in: $0.namespace) }
        XCTAssertTrue(sizes[0] > 0 && sizes[0] < sizes[1] && sizes[1] < sizes[2])
        XCTAssertEqual(sizes.reduce(0, +), store.size())
        try store.clear(in: spaces[0].namespace)
        XCTAssertNil(store.read(slot, in: spaces[0])); XCTAssertEqual(try store.size(in: spaces[0].namespace), 0)
        for i in [1, 2] {
            XCTAssertEqual(try store.size(in: spaces[i].namespace), sizes[i])
            XCTAssertEqual(store.read(slot, in: spaces[i]), [data[i]])
        }
        let reopened = ThumbnailSpace.sealed(ThumbnailSealer(master: first))
        XCTAssertEqual(spaces[1].namespace, reopened.namespace)
        try store.clear(in: reopened.namespace)
        try store.clear(in: reopened.namespace)
        XCTAssertNil(store.read(slot, in: spaces[1]))
        XCTAssertEqual(try store.size(in: spaces[2].namespace), sizes[2])
        XCTAssertEqual(store.read(slot, in: spaces[2]), [data[2]])
    }
}
