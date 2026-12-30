import XCTest
import Foundation
import CryptoKit
@testable import FileManagerCore

final class MediaReaderIOTests: XCTestCase {
    func testWriteDataAcceptsNonzeroBasedViewsAcrossSeveralRecordsWithoutPrefixOrSuffix() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let chunk = CryptoReader.chunkSize, skip = 135
        var backing = Data(count: 2 * chunk + 500)
        backing.withUnsafeMutableBytes { bytes in
            let buffer = bytes.bindMemory(to: UInt8.self)
            for i in buffer.indices { buffer[i] = UInt8(truncatingIfNeeded: (i &* 79) ^ (i >> 7)) }
        }
        let key = SymmetricKey(size: .bits256)
        for size in [0, 17, chunk, 2 * chunk + 1] {
            let source = backing[skip..<(skip + size)], id = UUID(), destination = directory.appendingPathComponent(id.uuidString)
            XCTAssertEqual(source.startIndex, skip)
            try CryptoReader.write(data: source, to: destination, master: key, id: id)
            let reader = try CryptoReader(url: destination, master: key, expectedID: id)
            defer { reader.revoke() }
            XCTAssertEqual(reader.size, UInt64(size))
            XCTAssertEqual(try reader.all(limit: size), source)
        }
    }

    func testDirectPullsMatchOriginalIncludingUnalignedBoundariesAndEOF() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let chunk = CryptoReader.chunkSize, n = 3 * chunk + 37
        var input = Data(count: n)
        input.withUnsafeMutableBytes { raw in
            let p = raw.bindMemory(to: UInt8.self)
            for i in p.indices { p[i] = UInt8(truncatingIfNeeded: (i &* 29) ^ (i >> 11)) }
        }
        let key = SymmetricKey(size: .bits256), id = UUID()
        try CryptoReader.write(data: input, to: file, master: key, id: id)
        let reader = try CryptoReader(url: file, master: key, expectedID: id)
        defer { reader.revoke() }
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
        defer { buffer.deallocate() }
        var seed: UInt64 = 0x6d65646961
        for i in 0..<1536 {
            seed = seed &* 6364136223846793005 &+ 1
            let off: Int
            switch i % 6 {
            case 0: off = chunk - 17
            case 1: off = 3 * chunk - 1
            case 2: off = n
            case 3: off = 1
            case 4: off = 2 * chunk + 1
            default: off = Int(seed % UInt64(n + 1))
            }
            let want = Int((seed >> 32) % 4097)
            let got = try reader.read(offset: UInt64(off), into: buffer, count: want)
            // Returning a bogus count is a test failure, not a length to trust for a
            // raw-pointer copy or subscripting the reference payload.
            let expected = min(want, n - off)
            guard got == expected else {
                return XCTFail("Read \(i) at \(off): expected \(expected) bytes, got \(got)")
            }
            let actual = Data(bytes: buffer, count: got)
            XCTAssertEqual(actual, input.subdata(in: off..<(off + got)))
            XCTAssertEqual(actual, try reader.read(offset: UInt64(off), count: want))
        }
        reader.revoke()
        XCTAssertThrowsError(try reader.read(offset: 0, into: buffer, count: 0))
    }

    func testTruncatedSecondRecordDoesNotPartiallyAlterCallerBuffer() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let key = SymmetricKey(size: .bits256), id = UUID(), block = CryptoReader.chunkSize
        try CryptoReader.write(data: Data(repeating: 19, count: block + 128), to: file, master: key, id: id)
        let reader = try CryptoReader(url: file, master: key, expectedID: id)
        defer { reader.revoke() }
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: UInt64(64 + block + 28 + 7))
        try handle.close()
        var bytes = [UInt8](repeating: 0xca, count: 64)
        try bytes.withUnsafeMutableBufferPointer { out in
            XCTAssertThrowsError(try reader.read(offset: UInt64(block - 32), into: XCTUnwrap(out.baseAddress), count: 64))
        }
        XCTAssertEqual(bytes, [UInt8](repeating: 0xca, count: 64))
    }
}
