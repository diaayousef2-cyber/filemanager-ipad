import Foundation
import XCTest
@testable import FileManagerCore

final class ResumeCustodyTests: XCTestCase {
    func testOldDamageWitnessCannotDisplaceAValidSameLengthReplacement() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ResumeWitness-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let live = root.appendingPathComponent("Positions.json")
        var valid = ResumeBook()
        XCTAssertTrue(valid.record(key: "movie", name: "Movie", position: 90, duration: 600, now: .distantPast))
        let healthy = try valid.encoded(), damaged = Data(repeating: 0x23, count: healthy.count)
        try damaged.write(to: live)
        let witness = try FileSystemSupport.Stamp(live)
        try healthy.write(to: live, options: .atomic)
        try fm.setAttributes([.modificationDate: witness.modified], ofItemAtPath: live.path)
        XCTAssertNil(ResumeBook.setAside(live, original: witness, bytes: damaged))
        XCTAssertEqual(try Data(contentsOf: live), healthy)
        XCTAssertEqual(ResumeBook.open(live), valid)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path), [live.lastPathComponent])
    }

    func testOversizedHistorySurvivesAllNumberedRecoveryNamesBeingTaken() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ResumeLarge-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let live = root.appendingPathComponent("History.json")
        let marker = Data("kept prefix".utf8), length = UInt64(ResumeBook.maximumEncodedBytes) + 1
        try marker.write(to: live)
        let extend = try FileHandle(forWritingTo: live)
        try extend.truncate(atOffset: length); try extend.close()
        var existing: [String: Data] = [:]
        for n in 1...32 {
            let suffix = n == 1 ? "" : " \(n)", name = "History.damaged" + suffix + ".json"
            let bytes = Data("prior generation \(n)".utf8)
            try bytes.write(to: root.appendingPathComponent(name)); existing[name] = bytes
        }
        XCTAssertEqual(ResumeBook.open(live), ResumeBook())
        let names = try fm.contentsOfDirectory(atPath: root.path)
        XCTAssertEqual(names.count, existing.count + 1)
        for (name, expected) in existing { XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(name)), expected) }
        let archived = root.appendingPathComponent(try XCTUnwrap(names.first { existing[$0] == nil }))
        XCTAssertNotEqual(archived, live); XCTAssertEqual(try FileSystemSupport.Stamp(archived).length, length)
        let read = try FileHandle(forReadingFrom: archived); defer { try? read.close() }
        XCTAssertEqual(try BoundedIO.readUpTo(read, count: marker.count), marker)
    }

    func testRecoveringDamagedPublicPlaybackHistoryNeverRemovesAnOccupiedDirectoryOrPriorBytes() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ResumeCustody-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("Playback Positions.json")
        let occupied = root.appendingPathComponent("Playback Positions.damaged.json")
        try fm.createDirectory(at: occupied, withIntermediateDirectories: false)
        let nested = occupied.appendingPathComponent("must-stay.txt"), sentinel = Data("other saved content".utf8)
        try sentinel.write(to: nested)
        let earlier = Data("interrupted history, generation one".utf8)
        let later = Data("interrupted history, generation two".utf8)
        func files() throws -> [URL: Data] {
            var result: [URL: Data] = [:]
            for url in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isRegularFileKey]) {
                if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                    result[url] = try Data(contentsOf: url)
                }
            }
            return result
        }
        try earlier.write(to: source)
        XCTAssertEqual(ResumeBook.open(source), ResumeBook())
        XCTAssertEqual(try Data(contentsOf: nested), sentinel)
        XCTAssertFalse(fm.fileExists(atPath: source.path))
        let first = try files()
        XCTAssertEqual(first.count, 1)
        let firstURL = try XCTUnwrap(first.first(where: { $0.value == earlier })?.key)
        try later.write(to: source)
        XCTAssertEqual(ResumeBook.open(source), ResumeBook())
        let both = try files()
        // Two different archived generations, not the same overwritten file counted twice.
        XCTAssertEqual(both[firstURL], earlier)
        XCTAssertEqual(both.values.filter { $0 == later }.count, 1)
        XCTAssertEqual(both.count, 2)
        XCTAssertEqual(try Data(contentsOf: nested), sentinel)
        XCTAssertEqual(ResumeBook.open(source), ResumeBook())
        XCTAssertEqual(try files(), both, "Rereading a missing live book must not write another archive")
    }
}
