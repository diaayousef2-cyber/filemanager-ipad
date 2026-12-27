import XCTest
import CommonCrypto
#if canImport(CryptoKit)
import CryptoKit
#endif
@testable import FileManagerCore

/// Download bookkeeping, payload checks, encrypted spools and private-library adoption (A10).
final class TransferCoreTests: XCTestCase {
    func testBlockMapAgainstAReferenceSet() throws {
        var seed: UInt64 = 0xB10C_2026
        for _ in 0..<300 {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let total = Int64(seed % (300 * 1_048_576)) + 1
            var map = BlockMap(total: total)
            var reference = Set<Int>()
            for _ in 0..<Int(seed % 400) {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                let block = Int(seed >> 33) % max(1, map.count)
                map.insert(block); reference.insert(block)
            }
            XCTAssertEqual(map.done, reference.count)
            let gaps = map.gaps.flatMap { Array($0) }
            XCTAssertEqual(Set(gaps), Set(0..<map.count).subtracting(reference))
            let decoded = try JSONDecoder().decode(BlockMap.self, from: JSONEncoder().encode(map))
            XCTAssertEqual(decoded, map)
        }
        XCTAssertThrowsError(try JSONDecoder().decode(BlockMap.self, from: Data(#"{"count":5,"bits":"AA=="}"#.utf8)))
    }

    /// A reference owner table is separate from the bitmap and scheduler under test. Assign,
    /// split, consume and sometimes release work until every originally missing block is done.
    private func verifyRegionOwnership(count: Int, slots: Int, seed: UInt64, dense: Bool) throws {
        var random = seed
        func next(_ bound: Int) -> Int {
            random = random &* 6364136223846793005 &+ 1442695040888963407
            return Int((random >> 32) % UInt64(bound))
        }
        var map = BlockMap(total: Int64(count) * BlockMap.size)
        // 1: already durable before starting; 2: newly completed exactly once; 0: still needed.
        var reference = [UInt8](repeating: 0, count: count)
        for i in 0..<count where (dense ? next(3) == 0 : i % 8191 == 4) {
            reference[i] = 1; map.insert(i)
        }
        let initiallyPresent = reference.filter { $0 == 1 }.count
        var active: [RegionPlanner.Region] = [], accepted = 0, rounds = 0
        while !map.complete {
            while active.count < slots, let (part, owner) = RegionPlanner.next(map: map, active: active) {
                guard part.cursor >= 0, part.cursor < part.end, part.end <= count else { return XCTFail("Out-of-bounds claim") }
                if let owner {
                    guard active.indices.contains(owner), active[owner].cursor < part.cursor, active[owner].end == part.end
                    else { return XCTFail("Split changed the wrong owner's span") }
                    active[owner].end = part.cursor
                }
                guard !active.contains(where: { part.cursor < $0.end && $0.cursor < part.end }) else { return XCTFail("Simultaneous ownership") }
                active.append(part)
            }
            guard !active.isEmpty, rounds <= count else { return XCTFail("A missing range became unreachable") }
            let i = next(active.count)
            let amount = min(active[i].remaining, 1 + next(dense ? 7 : 257))
            let stop = active[i].cursor + amount
            for b in active[i].cursor..<stop {
                guard reference[b] == 0 else { return XCTFail("Previously complete block claimed twice") }
                reference[b] = 2; map.insert(b); accepted += 1
            }
            active[i].cursor = stop; rounds += 1
            if active[i].remaining == 0 || next(13) == 0 { active.remove(at: i) }
            if rounds % 149 == 0 { map = try JSONDecoder().decode(BlockMap.self, from: JSONEncoder().encode(map)) }
        }
        XCTAssertEqual(accepted, count - initiallyPresent); XCTAssertFalse(reference.contains(0))
        XCTAssertNil(map.firstGap()); XCTAssertNil(RegionPlanner.next(map: map, active: active))
        XCTAssertEqual(map.done, count); XCTAssertEqual(map.lastPresent, count > 0 ? count - 1 : nil)
    }

    func testRegionPlannerSharesWorkWithoutOverlap() throws {
        for seed in 1...384 { try verifyRegionOwnership(count: 1 + seed % 257, slots: 1 + seed % 32, seed: UInt64(seed), dense: true) }
        // Actual 200 GiB address space (204,800 blocks); this test doesn't allocate 200 GiB.
        try verifyRegionOwnership(count: 200 * 1024, slots: 32, seed: 0xface, dense: false)
    }

    func testBitmapWordEdgesAndDerivedBoundsSurviveRoundTrip() throws {
        for count in [0, 1, 63, 64, 65, 127, 128, 129, 511] {
            var map = BlockMap(total: Int64(count) * BlockMap.size), saved = Set<Int>()
            for b in 0..<count where b % 5 != 2 { map.insert(b); saved.insert(b) }
            for item in [map, try JSONDecoder().decode(BlockMap.self, from: JSONEncoder().encode(map))] {
                XCTAssertEqual(item.lastPresent, saved.max())
                for start in -1...(count + 1) {
                    let lower = min(count, max(0, start))
                    XCTAssertEqual(item.firstGap(from: start), (lower..<count).first { !saved.contains($0) })
                    XCTAssertEqual(item.gapEnd(from: start), (lower..<count).first(where: saved.contains) ?? count)
                }
            }
            let empty = BlockMap(total: Int64(count) * BlockMap.size)
            XCTAssertNil(empty.lastPresent); XCTAssertEqual(empty.firstGap(), count == 0 ? nil : 0)
        }
        XCTAssertEqual(BlockMap(total: .max).count, Int(DownloadPolicy.maximum / BlockMap.size))
        XCTAssertEqual(BlockMap(total: .min).count, 0)
        XCTAssertNil(RegionPlanner.next(map: BlockMap(total: 4 * BlockMap.size), active: [.init(cursor: 0, end: 4)], minimum: .max))
    }

    func testPayloadSniffingFindsDisguisedSegments() {
        var ts = Data()
        for _ in 0..<5 { var packet = Data(repeating: 0xFF, count: 188); packet[0] = 0x47; ts.append(packet) }
        XCTAssertEqual(StreamPayload.sniff(ts).kind, .transportStream)
        // A PNG header put in front of the transport stream.
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + Data(repeating: 7, count: 300)
        let disguised = StreamPayload.sniff(png + ts)
        XCTAssertEqual(disguised.kind, .transportStream)
        XCTAssertEqual(disguised.skip, png.count)
        XCTAssertEqual(StreamPayload.sniff(Data([0, 0, 0, 24]) + Data("styp".utf8) + Data(count: 16)).kind, .fragmentedMP4)
        XCTAssertEqual(StreamPayload.sniff(Data("WEBVTT\n\n".utf8)).kind, .webVTT)
        XCTAssertTrue(StreamPayload.looksLikePage(Data("  <!DOCTYPE html><title>Expired</title>".utf8)))
        XCTAssertFalse(StreamPayload.looksLikePage(ts))
    }

    func testAES128MatchesCommonCrypto() throws {
        let key = Data((0..<16).map { UInt8($0) }), iv = Data(repeating: 9, count: 16)
        let plain = Data((0..<1000).map { UInt8($0 % 251) })
        var cipher = Data(count: plain.count + 16), moved = 0
        _ = cipher.withUnsafeMutableBytes { out in plain.withUnsafeBytes { input in key.withUnsafeBytes { k in iv.withUnsafeBytes { v in
            CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding), k.baseAddress, 16, v.baseAddress, input.baseAddress, plain.count, out.baseAddress, out.count, &moved)
        } } } }
        cipher.removeSubrange(moved...)
        XCTAssertEqual(try HLSDecryption.decrypt(cipher, key: key, iv: iv), plain)
        XCTAssertThrowsError(try HLSDecryption.decrypt(cipher.dropLast(3), key: key, iv: iv))
    }

    func testRepeatedCheckpointDoesNotRewriteAndRevocationStopsBufferedReads() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let tail = url.appendingPathExtension("tail")
        defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: tail) }
        let spool = try SealedSpool(url: url, key: SymmetricKey(size: .bits256), identity: UUID())
        try spool.append(Data(repeating: 91, count: 3 * SealedSpool.block + 77))
        let first = try spool.commit()
        // The acknowledged checkpoint is the tail, not the full-slot file.
        let before = try FileSystemSupport.Stamp(url), tailBefore = try FileSystemSupport.Stamp(tail)
        let checkpoint = try Data(contentsOf: tail)
        let reader = try spool.reader()
        XCTAssertEqual(try spool.commit(), first)
        XCTAssertEqual(try FileSystemSupport.Stamp(url), before)
        XCTAssertEqual(try FileSystemSupport.Stamp(tail), tailBefore)
        XCTAssertEqual(try Data(contentsOf: tail), checkpoint)
        XCTAssertEqual(try reader.read(1), Data([91]))
        spool.revoke()
        XCTAssertThrowsError(try reader.read(1))
        XCTAssertThrowsError(try spool.append(Data([1])))
        XCTAssertThrowsError(try spool.commit())
    }

    func testSealedSpoolResumesFromItsCommittedLengthAndRefusesTampering() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: url.appendingPathExtension("tail")) }
        let key = SymmetricKey(size: .bits256), id = UUID()
        var expected = Data()
        do {
            let spool = try SealedSpool(url: url, key: key, identity: id)
            for index in 0..<7 { let piece = Data(repeating: UInt8(index), count: 400_000); expected.append(piece); try spool.append(piece) }
            XCTAssertEqual(try spool.commit(), Int64(expected.count))
            try spool.append(Data(repeating: 0xEE, count: 10)) // never committed
            spool.close()
        }
        let reopened = try SealedSpool(url: url, key: key, identity: id)
        XCTAssertEqual(reopened.length, Int64(expected.count))
        try reopened.truncate(to: 1_500_000)
        try reopened.append(Data(repeating: 0x42, count: 5))
        let reader = try reopened.reader()
        let payload = expected.prefix(1_500_000) + Data(repeating: 0x42, count: 5)
        let step = 333_333
        var read = Data()
        // Bound the probe by the known payload, so a replay regression fails
        // immediately instead of growing a test buffer until the process dies.
        for offset in stride(from: 0, to: payload.count, by: step) {
            let piece = try reader.read(step)
            XCTAssertEqual(piece.count, min(step, payload.count - offset))
            read.append(piece)
        }
        XCTAssertEqual(read, payload)
        for amount in [1, 0, step, 1] { XCTAssertTrue(try reader.read(amount).isEmpty) }
        reopened.close()
        XCTAssertThrowsError(try SealedSpool(url: url, key: SymmetricKey(size: .bits256), identity: id))
        try flipSpoolByte(in: url, at: 40)
        // On reopen, the last committed full slot is checked immediately.
        XCTAssertThrowsError(try SealedSpool(url: url, key: key, identity: id))
    }

    private func flipSpoolByte(in url: URL, at offset: UInt64) throws {
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: offset)
        let byte = try XCTUnwrap(try handle.read(upToCount: 1)?.first)
        try handle.seek(toOffset: offset)
        try handle.write(contentsOf: Data([byte ^ 1]))
    }

    func testSealedSpoolReaderDoesNotReplayConsumedSlotAfterReadErrorOrExactEOF() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: url.appendingPathExtension("tail")) }
        let spool = try SealedSpool(url: url, key: SymmetricKey(size: .bits256), identity: UUID())
        defer { spool.close() }
        let first = Data(repeating: 17, count: SealedSpool.block)
        let second = Data(repeating: 23, count: SealedSpool.block)
        try spool.append(first); try spool.append(second)

        let complete = try spool.reader()
        XCTAssertEqual(try complete.read(first.count), first)
        XCTAssertEqual(try complete.read(second.count), second)
        for amount in [0, 1, 1] { XCTAssertTrue(try complete.read(amount).isEmpty) }

        let damaged = try spool.reader()
        XCTAssertEqual(try damaged.read(first.count), first)
        try flipSpoolByte(in: url, at: UInt64(SealedSpool.slot + 40))
        // A retry must encounter the same damaged record, not the first one again.
        for _ in 0..<2 { XCTAssertThrowsError(try damaged.read(5)) }
    }

    /// A private download written in random order becomes a library file with one record.
    func testPrivateDownloadIsAdoptedWithoutCopyingAndStatesStaySealed() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = VaultStore(root: root.appendingPathComponent("Index"), keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "2468")
        let id = UUID(), size: Int64 = 3 * 1_048_576 + 12_345
        let content = Data((0..<Int(size)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let url = try await vault.incomingLocation(id, suffix: "dat")
        let writer = try CryptoBlobWriter(url: url, keys: try await vault.blobKeys(id), size: UInt64(size), create: true)
        for chunk in [3, 1, 0, 2] {
            let start = chunk * CryptoBlobWriter.chunkSize
            XCTAssertNil(try writer.read(chunk: chunk))
            try writer.write(chunk: chunk, content.subdata(in: start..<min(content.count, start + CryptoBlobWriter.chunkSize)))
        }
        XCTAssertEqual(try writer.read(chunk: 2), content.subdata(in: 2 * 1_048_576..<3 * 1_048_576))
        try writer.synchronize(); writer.revoke()
        try await vault.saveTransferState(id, Data("state".utf8))
        let index = await vault.transferStateIndex()
        let stateIDs = try XCTUnwrap(index)
        XCTAssertEqual(stateIDs.ids, [id])
        let stateData = await vault.transferState(id, session: stateIDs.session)
        XCTAssertEqual(stateData, Data("state".utf8))
        let raw = try Data(contentsOf: url.deletingLastPathComponent().appendingPathComponent(id.uuidString.lowercased() + ".state"))
        XCTAssertNil(raw.range(of: Data("state".utf8)))
        let folder = try await vault.folder(["Downloads", "Videos"], under: nil)
        let item = try await vault.adoptBlob(id, name: "movie.mp4", parent: folder)
        XCTAssertEqual(item.size, size)
        let reader = try await vault.reader(for: item.id)
        XCTAssertEqual(try reader.all(limit: 8 * 1_048_576), content)
        try await vault.discardTransfer(id)
        let after = await vault.transferStateIndex()
        XCTAssertTrue(after?.ids.isEmpty == true)
        // A stream: imported from a spool through a reader of known length.
        let streamed = try await vault.importStream(length: 1000, name: "clip.mp4", parent: folder, source: DataByteSource(Data(repeating: 5, count: 1000)))
        XCTAssertEqual(streamed.size, 1000)
        let listed = try await vault.list(parent: folder).map(\.name).sorted()
        XCTAssertEqual(listed, ["clip.mp4", "movie.mp4"])
        // An incomplete blob is refused.
        let broken = UUID()
        let partial = try CryptoBlobWriter(url: try await vault.incomingLocation(broken, suffix: "dat"), keys: try await vault.blobKeys(broken), size: 2 * 1_048_576, create: true)
        try partial.write(chunk: 0, Data(repeating: 1, count: 1_048_576)); partial.revoke()
        do { _ = try await vault.adoptBlob(broken, name: "broken.bin", parent: nil); XCTFail("An incomplete download must not become a file") } catch {}
        await vault.lock()
    }

    func testCompletedPrivateDownloadReceiptSurvivesInterruptionAndSkipsIdenticalCheckpoints() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = VaultStore(root: root, keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "2468")
        let id = UUID(), bytes = Data("direct download".utf8), checkpoint = Data("checkpoint".utf8)
        let file = try await vault.incomingLocation(id, suffix: "dat")
        let state = try await vault.incomingLocation(id, suffix: "state")
        let writer = try CryptoBlobWriter(url: file, keys: try await vault.blobKeys(id), size: UInt64(bytes.count), create: true)
        try writer.write(chunk: 0, bytes); try writer.synchronize(); writer.revoke()
        try await vault.saveTransferState(id, checkpoint)
        let originalStamp = try FileSystemSupport.Stamp(state)
        try await vault.saveTransferState(id, checkpoint)
        XCTAssertEqual(try FileSystemSupport.Stamp(state), originalStamp)
        let first = try await vault.adoptBlob(id, name: "direct.bin", parent: nil)
        let repeated = try await vault.adoptBlob(id, name: "duplicate.bin", parent: nil)
        XCTAssertEqual(first, repeated)
        // Simulate a crash before the app removes the completed state.
        await vault.lock(); try await vault.unlock(passcode: "2468")
        let resumed = await vault.transferStateIndex()
        XCTAssertTrue(resumed?.ids.contains(id) == true, "Main output alone is not a terminal receipt")
        XCTAssertTrue(FileManager.default.fileExists(atPath: state.path))
        let existingDirect = try await vault.completedTransferItem(id)
        XCTAssertEqual(existingDirect, first)
        try await vault.discardTransfer(id)

        let streamed = UUID(), media = Data("streamed download".utf8)
        let streamState = try await vault.incomingLocation(streamed, suffix: "state")
        try await vault.saveTransferState(streamed, checkpoint)
        let spool = try await vault.sealedSpool(for: streamed, track: 0)
        try spool.append(media); _ = try spool.commit()
        let item = try await vault.importStream(length: Int64(media.count), name: "stream.bin", parent: nil, source: try spool.reader(), itemID: streamed)
        let again = try await vault.importStream(length: Int64(media.count), name: "would duplicate.bin", parent: nil, source: DataByteSource(media), itemID: streamed)
        XCTAssertEqual(item, again)
        await vault.lock(); try await vault.unlock(passcode: "2468")
        let states = await vault.transferStateIndex()
        XCTAssertTrue(states?.ids.contains(streamed) == true, "Keep remaining subtitle or track spools")
        XCTAssertTrue(FileManager.default.fileExists(atPath: streamState.path))
        let pendingID = UUID()
        try await vault.saveTransferState(pendingID, checkpoint)
        let oldSessionData = await vault.transferState(pendingID, session: try XCTUnwrap(resumed).session)
        XCTAssertNil(oldSessionData, "A stale session token cannot read the next unlocked library")
        let currentStateData = await vault.transferState(pendingID, session: try XCTUnwrap(states).session)
        XCTAssertEqual(currentStateData, checkpoint)
        try await vault.discardTransfer(pendingID)
        let existingStream = try await vault.completedTransferItem(streamed)
        XCTAssertEqual(existingStream, item)
        // A distinct requested sidecar has an independently retryable ID.
        let subtitle = VaultStore.transferOutputID(streamed, role: "subtitle", index: 0)
        XCTAssertNotEqual(subtitle, streamed)
        XCTAssertEqual(subtitle, VaultStore.transferOutputID(streamed, role: "subtitle", index: 0))
        XCTAssertNotEqual(subtitle, VaultStore.transferOutputID(streamed, role: "subtitle", index: 1))
        let subData = Data("captions".utf8)
        let firstSub = try await vault.importData(subData, name: "caption.vtt", parent: nil, itemID: subtitle)
        let secondSub = try await vault.importData(subData, name: "duplicate.vtt", parent: nil, itemID: subtitle)
        XCTAssertEqual(firstSub, secondSub)
        try await vault.discardTransfer(streamed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: streamState.path))
        let files = try await vault.allFiles()
        XCTAssertEqual(Set(files.map(\.id)), Set([id, streamed, subtitle]))
        let reader = try await vault.reader(for: streamed)
        XCTAssertEqual(try reader.all(), media)
        await vault.release(reader); await vault.lock()
    }

    func testSubtitlesFromHLSSegmentsAreJoinedOnTheVideoTimeline() {
        let first = "WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:126000,LOCAL:00:00:00.000\n\n00:00:00.200 --> 00:00:01.800 align:start\nHello\n\n00:00:01.900 --> 00:00:02.000\nSplit"
        let second = "WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:306000,LOCAL:00:00:00.000\n\n00:00:00.000 --> 00:00:00.500\nSplit\n\n00:00:00.600 --> 00:00:01.000\nWorld"
        let cues = SubtitleMerge.webVTT([(first, 0), (second, 0)], shifts: [0: -1.4], mapped: true)
        let document = SubtitleMerge.document(cues)
        XCTAssertTrue(document.hasPrefix("WEBVTT"))
        XCTAssertTrue(document.contains("00:00:00.200 --> 00:00:01.800 align:start\nHello"))
        XCTAssertTrue(document.contains("00:00:01.900 --> 00:00:02.500\nSplit"))
        XCTAssertTrue(document.contains("00:00:02.600 --> 00:00:03.000\nWorld"))
        let ttml = Data(#"<tt xmlns="http://www.w3.org/ns/ttml" ttp:tickRate="10" xmlns:ttp="http://www.w3.org/ns/ttml#parameter"><body><div><p begin="10t" end="00:00:02.5">One<br/>Two</p><p begin="3s" dur="1s"><span>Three</span></p></div></body></tt>"#.utf8)
        let converted = SubtitleMerge.document(SubtitleMerge.ttml(ttml))
        XCTAssertTrue(converted.contains("00:00:01.000 --> 00:00:02.500\nOne\nTwo"))
        XCTAssertTrue(converted.contains("00:00:03.000 --> 00:00:04.000\nThree"))
        // DASH WebVTT sits on the stream's own timeline: each period's cues move with the video.
        let period = "WEBVTT\n\n00:00:01.000 --> 00:00:02.000\nSecond period"
        let dash = SubtitleMerge.document(SubtitleMerge.webVTT([(period, 1)], shifts: [0: 0, 1: 30], mapped: false))
        XCTAssertTrue(dash.contains("00:00:31.000 --> 00:00:32.000\nSecond period"), dash)
        // Wall-clock TTML (a live stream) lands on the saved video's timeline through the offset.
        let live = Data(#"<tt xmlns="http://www.w3.org/ns/ttml"><body><div><p begin="1700000002s" end="1700000003s">Live</p></div></body></tt>"#.utf8)
        XCTAssertTrue(SubtitleMerge.document(SubtitleMerge.ttml(live, offset: -1_700_000_000)).contains("00:00:02.000 --> 00:00:03.000\nLive"))
    }

    func testLanguagesAndNames() {
        XCTAssertEqual(MediaLanguage.code("en-US"), "eng")
        XCTAssertEqual(MediaLanguage.code("fre"), "fra")
        XCTAssertEqual(MediaLanguage.code("ara"), "ara")
        XCTAssertEqual(MediaLanguage.code(nil), "und")
        XCTAssertEqual(MediaLanguage.code("xx"), "und")
    }
}
