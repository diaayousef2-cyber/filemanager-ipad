import XCTest
import Foundation
import FileManagerCore
@testable import FileManager

/// The issuer, response and files are all in memory; no server, user media or login is needed.
@MainActor final class DownloadIntegrityTests: XCTestCase {
    private let url = URL(string: "https://download.example/test")!

    func testInputLinksKeepIndependentCredentialsAndTrackSubtitlesAndDelimiters() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let center = DownloadCenter.testing(root), model = AddDownloadsModel(center: center)
        let one = URL(string: "https://a.example/clip")!, two = URL(string: "https://b.example/clip")!, three = URL(string: "https://c.example/clip")!
        model.text = "https://alice:one@a.example/clip\nhttps://bob:two@b.example/clip\nhttps://c.example/clip"
        XCTAssertEqual(model.links, [one, two, three]); XCTAssertEqual(model.secrets(for: one)?.login?.user, "alice")
        XCTAssertEqual(model.secrets(for: two)?.login?.user, "bob"); XCTAssertNil(model.secrets(for: three))
        model.headers = "X-Fixture: fixture"; model.user = "explicit"; model.password = "entered"
        XCTAssertEqual(model.secrets(for: one)?.headers?["X-Fixture"], "fixture")
        XCTAssertNil(model.secrets(for: two)?.headers?["X-Fixture"])
        XCTAssertEqual(model.secrets(for: two)?.login?.password, "two")
        model.text = three.absoluteString
        XCTAssertNil(model.secrets(for: three)); XCTAssertTrue(model.password.isEmpty)
        XCTAssertNotEqual(center.key(.init(video: "a", audio: ["b,c"], subtitles: ["one"])), center.key(.init(video: "a", audio: ["b", "c"], subtitles: ["one"])))
        XCTAssertNotEqual(center.key(.init(video: "a", subtitles: ["one"])), center.key(.init(video: "a", subtitles: ["two"])))
    }

    func testExportingACompletedPrivateDownloadAsksBeforeCreatingAnyReadableCopy() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppModel.testing(root)
        await app.start(); try await app.openTestVault()
        let file = try await app.vault.importData(Data("fixture".utf8), name: "fixture.txt", parent: nil)
        var row = DownloadItem(id: UUID(), name: "fixture.txt", state: .completed, location: .vaultItem(file.id))
        row.isPrivate = true; app.downloads.insert([row])
        try await app.exportDownload(row)
        guard case .exportToFiles(let chosen)? = app.confirmation else { return XCTFail("Readable export needs explicit confirmation") }
        XCTAssertEqual(chosen.map(\.vaultID), [file.id])
        app.confirmation = nil; app.lock()
        do { try await app.exportDownload(row); XCTFail("An old download could export after locking") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertNil(app.confirmation)
    }

    func testPageRefreshCannotReplaceAnotherPartiallySavedPayloadFormat() {
        var r = DownloadRecord(id: UUID(), source: url, kind: .stream, name: "kept")
        XCTAssertTrue(r.canUse(.file)); XCTAssertTrue(r.canUse(.stream)); XCTAssertTrue(r.canUse(.player))
        var f = FileCheckpoint(url: url, name: "kept")
        f.total = 20; f.blocks = BlockMap(total: 20); f.tails = [0: 4]; r.file = f
        XCTAssertTrue(r.canUse(.file)); XCTAssertFalse(r.canUse(.stream)); XCTAssertFalse(r.canUse(.player))
        r.file = nil; r.stream = StreamProgress(tracks: 1); r.stream?.tracks[0].appended = 1
        XCTAssertFalse(r.canUse(.file)); XCTAssertTrue(r.canUse(.stream)); XCTAssertFalse(r.canUse(.player))
    }

    func testRelinkAndRelaunchDoNotGiveAMirrorTheOriginalSitesCredentials() throws {
        let mirror = URL(string: "https://mirror.example/elsewhere")!, third = URL(string: "https://other.example/file")!
        let secret = DownloadSecrets(login: DownloadLogin(user: "fixture", password: "fixture"), headers: ["X-Original": "fixture"]).supplied(at: url)
        let restored = try JSONDecoder().decode(DownloadSecrets.self, from: JSONEncoder().encode(secret))
        let context = DownloadCenter.context(page: nil, userAgent: nil, secrets: restored, origin: mirror, headers: ["X-Mirror": "fixture"])
        let http = TransferHTTP(identity: .init(cookies: [], context: context, login: restored.login, loginOrigin: restored.loginOrigin))
        defer { http.close() }
        for (target, receivesOriginal, receivesMirror) in [(url, true, false), (mirror, false, true), (third, false, false)] {
            let request = http.prepared(URLRequest(url: target), media: false)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization") != nil, receivesOriginal)
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Original") != nil, receivesOriginal)
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Mirror") != nil, receivesMirror)
        }
    }

    func testDecodedSparseTailsCannotOverflowOrDoubleCountRows() throws {
        var state = FileCheckpoint(url: url, name: "original")
        state.total = BlockMap.size * 2 + 15
        state.blocks = BlockMap(total: state.total!)
        state.blocks?.insert(0)
        state.tails = [.min: .max, .max: .max, -1: .max, 0: 42, 1: 12, 2: 15]
        var read = try JSONDecoder().decode(FileCheckpoint.self, from: JSONEncoder().encode(state))
        XCTAssertNil(read.length(of: .min)); XCTAssertNil(read.length(of: .max))
        XCTAssertEqual(read.saved, BlockMap.size + 12)
        XCTAssertEqual(read.claimedExtent, BlockMap.size + 12)
        read.tidyTails()
        XCTAssertEqual(read.tails, [1: 12])
        XCTAssertEqual(read.saved, BlockMap.size + 12)
    }

    func testHTMLAndManifestCannotReclassifyAPartialBlockOnlyJob() async throws {
        for mime in ["text/html", "application/vnd.apple.mpegurl"] {
            var state = FileCheckpoint(url: url, name: "kept.bin")
            state.total = BlockMap.size; state.blocks = BlockMap(total: BlockMap.size); state.ranges = true
            state.etag = "\"ours\""; state.tails = [0: 17]
            let store = MemoryBlocks([0: Data(repeating: 1, count: 17)])
            let transfer = FileTransfer(checkpoint: state, http: Fixture(mime: mime, body: Data("<html>".utf8)),
                                        connections: 1, mediaIntent: true, nameHint: nil, makeStore: { _ in store },
                                        persist: { _ in XCTFail("Replacement must not rewrite the record") }, progress: { _ in })
            do { _ = try await transfer.run(); XCTFail("Must reject replacement \(mime)") }
            catch { XCTAssertTrue(error is FileChanged, String(describing: error)) }
            XCTAssertEqual(transfer.checkpoint.tails, [0: 17])
            XCTAssertEqual(transfer.checkpoint.name, "kept.bin")
        }
    }

    func testRelinkingCompleteButUnpublishedBytesStillChecksTheNewResource() async throws {
        let saved = Data([1, 2, 3])
        for matches in [true, false] {
            let store = MemoryBlocks([0: saved])
            var state = FileCheckpoint(url: url, name: "three")
            state.total = 3; state.blocks = BlockMap(total: 3); state.blocks?.insert(0); state.relinked = true
            let body = matches ? saved : Data([1, 4, 3])
            let transfer = FileTransfer(checkpoint: state, http: Fixture(mime: "application/octet-stream", body: body),
                                        connections: 1, mediaIntent: false, nameHint: nil, makeStore: { _ in store }, persist: { _ in }, progress: { _ in })
            if matches {
                guard case .completed(let final) = try await transfer.run() else { return XCTFail("Coherent relink did not finish") }
                XCTAssertNil(final.relinked)
            } else {
                do { _ = try await transfer.run(); XCTFail("Accepted a changed completed-stage relink") }
                catch { XCTAssertTrue(error is FileChanged) }
            }
            XCTAssertEqual(try store.read(block: 0, length: 3), saved)
        }
    }

    func testWholeResponseChecksLatePartialPrefixBeforePublishingAnyHoles() async throws {
        let size = Int(BlockMap.size) * 2 + 30
        for matches in [false, true] {
            var state = FileCheckpoint(url: url, name: "original.bin")
            state.total = Int64(size); state.blocks = BlockMap(total: Int64(size)); state.ranges = false
            state.tails = [2: 7]
            let original = Data(repeating: matches ? 0x31 : 0x41, count: 7)
            let store = MemoryBlocks([2: original])
            let transfer = FileTransfer(checkpoint: state, http: Fixture(mime: "application/octet-stream", body: Data(repeating: 0x31, count: size)),
                                        connections: 1, mediaIntent: false, nameHint: nil, makeStore: { _ in store }, persist: { _ in }, progress: { _ in })
            if matches {
                guard case .completed(let final) = try await transfer.run() else { return XCTFail("Expected completed file") }
                XCTAssertTrue(final.complete); XCTAssertNil(final.tails)
            } else {
                do { _ = try await transfer.run(); XCTFail("Accepted changed sparse prefix") }
                catch { XCTAssertTrue(error is FileChanged, String(describing: error)) }
                XCTAssertEqual(transfer.checkpoint.saved, 7); XCTAssertEqual(transfer.checkpoint.blocks?.done, 0)
                XCTAssertEqual(try store.read(block: 2, length: 7), original)
            }
        }
    }

    func testStreamRelinkComparesTheVideoWithoutWriting() async throws {
        let segments = [Data([1, 2]), Data([3, 4]), Data([5, 6])]
        let context = DownloadCenter.context(page: nil, userAgent: nil, secrets: nil, origin: url)
        let http = TransferHTTP(identity: .init(cookies: [], context: context, login: nil))
        defer { http.close() }
        for role in [StreamTrackPlan.Role.main, .subtitle] {
            let pieces = segments.enumerated().map { index, bytes in
                StreamPlanPiece(url: URL(string: "data:video/mp4;base64," + bytes.base64EncodedString())!,
                                range: nil, key: nil, sequence: UInt64(index), isInit: role == .main, region: index, duration: 1)
            }
            let plan = StreamPlan(format: .hls, source: url, tracks: [.init(role: role, pieces: pieces)],
                                  keys: [], live: false, duration: 3, quality: nil)
            for scenario in 0..<(role == .main ? 2 : 3) {
                var stored = Data()
                for (i, segment) in segments.enumerated() {
                    if role == .subtitle { stored.append(StreamTransfer.subtitleFrame(bytes: segment.count, region: scenario == 2 && i == 1 ? 7 : i)) }
                    stored.append(scenario == 1 && i == 1 ? Data([3, 9]) : segment)
                }
                var progress = StreamProgress(tracks: 1)
                progress.tracks[0].appended = 3; progress.tracks[0].length = Int64(stored.count)
                let engine = StreamTransfer(plan: plan, progress: progress, http: http, spools: [FrozenSpool(stored)], connections: 1,
                                            recording: nil, refresh: { _, _ in nil }, persist: { _, _ in XCTFail("Recheck wrote metadata") }, report: { _ in })
                let match = try await engine.matchesSaved()
                XCTAssertEqual(match, scenario == 0, "\(role), case \(scenario)")
            }
        }
    }

    func testDASHIndexDoesNotConsumeFollowingBoxesAsReferences() throws {
        var box = Data([0, 0, 0, 44, 115, 105, 100, 120, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 3, 232,
                        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 24, 0, 0, 3, 232, 0, 0, 0, 0])
        let good = try SegmentIndex.pieces(box, offset: 100, url: url)
        XCTAssertEqual(good.first?.range, HLSByteRange(offset: 144, length: 24))
        box[3] = 32
        XCTAssertThrowsError(try SegmentIndex.pieces(box, offset: 100, url: url))
        box[3] = 44; box[8] = 2
        XCTAssertThrowsError(try SegmentIndex.pieces(box, offset: 100, url: url))
        box[8] = 0; box[18] = 0; box[19] = 0
        XCTAssertThrowsError(try SegmentIndex.pieces(box, offset: 100, url: url))
    }

    func testDASHMetadataRejectsWrongRangeAndReadsExactOffsetWhenIgnored() async throws {
        let body = Data([0, 1, 2, 3, 4, 5, 6, 7])
        let ignored = RangeReply(status: 200, headers: ["Content-Length": "8"], body: body)
        let index = try await StreamInspector.metadataRange(url, span: 2..<5, http: ignored)
        XCTAssertEqual(index?.0, Data([2, 3, 4]))
        let probe = try await StreamInspector.metadataRange(url, span: 0..<1, serverMustHonorRange: true, http: ignored)
        XCTAssertNil(probe)
        let exact = RangeReply(status: 206, headers: ["Content-Range": "bytes 2-4/8", "Content-Length": "3"], body: Data([2, 3, 4]))
        let match = try await StreamInspector.metadataRange(url, span: 2..<5, http: exact)
        XCTAssertEqual(match?.0, Data([2, 3, 4]))
        let shifted = RangeReply(status: 206, headers: ["Content-Range": "bytes 3-5/8", "Content-Length": "3"], body: Data([3, 4, 5]))
        do { _ = try await StreamInspector.metadataRange(url, span: 2..<5, http: shifted); XCTFail("Accepted wrong offset") } catch {}
        let far = RangeReply(status: 200, headers: ["Content-Length": "214748364800"], body: Data())
        do { _ = try await StreamInspector.metadataRange(url, span: 100_000_000_000..<100_000_000_003, http: far); XCTFail("Scanned excessive prefix") } catch {}
    }

    private func noContentPiece(_ role: StreamTrackPlan.Role, isInit: Bool = false, range: HLSByteRange? = nil,
                                knownLength: Int64? = nil, headers: [String: String] = [:], body: Data = Data()) async throws -> Data {
        var part = StreamPlanPiece(url: url, range: range, key: nil, sequence: 0, isInit: isInit, region: 0, duration: 2)
        part.resourceLength = knownLength
        let plan = StreamPlan(format: .hls, source: url, tracks: [.init(role: role, pieces: [part])],
                              keys: [], live: false, duration: 2, quality: nil)
        let reply = RangeReply(status: 204, headers: headers, body: body)
        let engine = StreamTransfer(plan: plan, progress: .init(tracks: 1), http: reply, spools: [FrozenSpool(Data())],
                                    connections: 1, recording: nil, refresh: { _, _ in nil }, persist: { _, _ in }, report: { _ in })
        return try await engine.piece(0, 0, limit: 64)
    }

    func testNoContentMayRepresentAnEmptyOptionalSubtitleInterval() async throws {
        let plain = try await noContentPiece(.subtitle)
        XCTAssertEqual(plain, Data())
        let explicitlyEmpty = try await noContentPiece(.subtitle, headers: ["Content-Length": "0"])
        XCTAssertEqual(explicitlyEmpty, Data())
    }

    func testNoContentCannotStandInForRequiredOrNonemptyBytes() async {
        func refused(_ label: String, _ role: StreamTrackPlan.Role = .subtitle, isInit: Bool = false,
                     range: HLSByteRange? = nil, knownLength: Int64? = nil,
                     headers: [String: String] = [:], body: Data = Data()) async {
            do {
                _ = try await noContentPiece(role, isInit: isInit, range: range, knownLength: knownLength, headers: headers, body: body)
                XCTFail("Accepted 204 for \(label)")
            } catch { XCTAssertEqual(error as? FMError, .invalidData, label) }
        }
        await refused("video", .main)
        await refused("audio", .audio)
        await refused("subtitle initialization", isInit: true)
        await refused("requested subtitle byte range", range: .init(offset: 5, length: 2))
        await refused("known positive resource length", knownLength: 3)
        await refused("positive declared length", headers: ["Content-Length": "1"])
        await refused("unsolicited partial representation", headers: ["Content-Range": "bytes 0-0/*"])
        await refused("unexpected payload byte", body: Data([0x01]))
    }

    func testPaddedUnknownTotalAdmitsAnExactByteRange() async throws {
        let header = "BYTES 0003-0006/*", payload = Data([3, 4, 5, 6])
        let reply = RangeReply(status: 206, headers: ["Content-Range": header, "Content-Length": "4"], body: payload)
        let match = try await StreamInspector.metadataRange(url, span: 3..<7, http: reply)
        XCTAssertEqual(match?.0, payload)
        // Unknown is not a known size/validator for a saved resource.
        XCTAssertNil(DownloadPolicy.resourceLength(contentRange: header))
        XCTAssertFalse(DownloadPolicy.contentRange(header, expected: 3..<7, total: 7))
    }

    func testUnknownTotalStillRejectsWrongIntervalsAndByteCounts() async {
        let payload = Data([3, 4, 5, 6])
        func refused(_ header: String, body: Data, length: String? = nil, shortBody: Bool = false) async {
            var fields = ["Content-Range": header]
            fields["Content-Length"] = length
            let reply = RangeReply(status: 206, headers: fields, body: body)
            do {
                _ = try await StreamInspector.metadataRange(url, span: 3..<7, http: reply)
                XCTFail("Accepted \(header), header length \(length ?? "absent"), actual bytes \(body.count)")
            } catch {
                if shortBody { XCTAssertEqual(error as? TransferInterruption, .shortBody, header) }
                else { XCTAssertEqual(error as? FMError, .invalidData, header) }
            }
        }
        for header in ["bytes 0004-0007/*", "bytes 0006-0003/*", "bytes +3-6/*",
                       "bytes 3-6/**", "bytes 3-6/0", "bytes 3-6/6",
                       "bytes 3-9223372036854775808/*", "bytes " + String(repeating: "0", count: 128) + "3-6/*"] {
            await refused(header, body: payload)
        }
        await refused("bytes 0003-0006/*", body: payload, length: "5")
        await refused("bytes 3-6/*", body: Data([3, 4, 5]), length: "4", shortBody: true)
        await refused("bytes 0003-0006/*", body: Data([3, 4, 5, 6, 7]), length: "4")
        XCTAssertNil(DownloadPolicy.resourceLength(contentRange: "bytes 3-6/*"))
        XCTAssertFalse(DownloadPolicy.contentRange("bytes 3-6/*", expected: 3..<7, total: 7))
    }

    func testLongDASHPaddedUnknownTotalKeepsOneWholeUnversionedTrack() async throws {
        let original = StreamPlanPiece(url: url, range: nil, key: nil, sequence: 2, isInit: false, region: 0, duration: 90)
        let reply = RangeReply(status: 206, headers: ["Content-Range": "bytes 000-000/*", "Content-Length": "1"], body: Data([0x42]))
        let pieces = try await StreamInspector.split([original], http: reply)
        var expected = original; expected.wholeResource = true
        XCTAssertEqual(pieces, [expected], "A one-byte sizing probe is not an extent or a ranged payload.")
    }

    func testLongTrackIsReadInPartsAndAWholeOneNeverMixesTwoFiles() async throws {
        let original = StreamPlanPiece(url: url, range: nil, key: nil, sequence: 0, isInit: false, region: 0, duration: 100)
        let big = 20 << 20
        func probe(_ etag: String?) -> RangeReply {
            var headers = ["Content-Range": "bytes 0-0/\(big)", "Content-Length": "1"]
            headers["ETag"] = etag
            return RangeReply(status: 206, headers: headers, body: Data([1]))
        }
        let strong = try await StreamInspector.split([original], http: probe("\"one\""))
        XCTAssertEqual(strong.count, 3); XCTAssertTrue(strong.allSatisfy { $0.rangeCondition == "\"one\"" && $0.resourceLength == Int64(big) })
        let weak = try await StreamInspector.split([original], http: probe("W/\"one\""))
        XCTAssertEqual(weak.count, 1); XCTAssertEqual(weak.first?.wholeResource, true)
        XCTAssertNil(weak.first?.range); XCTAssertEqual(weak.first?.resourceLength, Int64(big))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let body = Data([0,0,0,16,102,116,121,112]) + Data(repeating: 7, count: 200_000)
        let partial = 128_000
        var one = original; one.wholeResource = true; one.resourceLength = Int64(body.count)
        let plan = StreamPlan(format: .dash, source: url, tracks: [.init(role: .main, pieces: [one])], keys: [], live: false, duration: 100, quality: nil)
        func engine(_ response: SegmentReply, _ spool: TransferSpool, _ progress: StreamProgress) -> StreamTransfer {
            StreamTransfer(plan: plan, progress: progress, http: response, spools: [spool], connections: 6, recording: nil,
                           limits: .init(piece: 512, pool: 2048, exceptional: 4096), refresh: { _,_ in nil }, persist: { _,_ in }, report: { _ in })
        }
        let spool = try PlainSpool(url: directory.appendingPathComponent("track"))
        defer { spool.close() }
        let interrupted = SegmentReply(body: Data(body.prefix(partial)), declared: body.count)
        let stopped = engine(interrupted, spool, .init(tracks: 1))
        do { _ = try await stopped.run(); XCTFail("Published a truncated resource") } catch {}
        XCTAssertEqual(stopped.snapshot.1.tracks[0].wholePrefix, Int64(partial)); XCTAssertEqual(stopped.snapshot.1.tracks[0].appended, 0)
        XCTAssertEqual(interrupted.requests.count, 1); XCTAssertNil(interrupted.requests.first?.value(forHTTPHeaderField: "Range"))
        var different = body; different[70_003] ^= 1
        let rejected = engine(.init(body: different, declared: body.count), spool, stopped.snapshot.1)
        do { _ = try await rejected.run(); XCTFail("Ignored an interior change") } catch { XCTAssertTrue(error is FileChanged) }
        XCTAssertEqual(spool.length, Int64(partial)); XCTAssertEqual(try spool.reader().read(partial), Data(body.prefix(partial)))
        let good = SegmentReply(body: body, declared: body.count), resumed = engine(good, spool, rejected.snapshot.1)
        let (_, completed) = try await resumed.run()
        XCTAssertEqual(completed.tracks[0].appended, 1); XCTAssertNil(completed.tracks[0].wholePrefix); XCTAssertEqual(completed.tracks[0].length, Int64(body.count))
        XCTAssertEqual(try spool.reader().read(body.count), body); XCTAssertEqual(good.requests.count, 1)
        let verifies = try await engine(.init(body: body, declared: body.count), spool, completed).matchesSaved()
        XCTAssertTrue(verifies)
    }

    func testLegacyUnversionedSlicesCannotPublishAMixedSameLengthTrack() async throws {
        let bytes = Data([0,0,0,16,102,116,121,112]) + Data(repeating: 9, count: 200_000)
        let cut = 90_000
        let pieces = [0..<cut, cut..<bytes.count].enumerated().map { i, span in
            var p = StreamPlanPiece(url: url, range: .init(offset: Int64(span.lowerBound), length: Int64(span.count)),
                                    key: nil, sequence: UInt64(i), isInit: false, region: 0, duration: 1)
            p.resourceLength = Int64(bytes.count); return p
        }
        let plan = StreamPlan(format: .dash, source: url, tracks: [.init(role: .main, pieces: pieces)], keys: [], live: false, duration: 2, quality: nil)
        for changed in [false, true] {
            var stored = bytes
            if changed { stored[100_003] ^= 1 }
            var progress = StreamProgress(tracks: 1)
            progress.tracks[0].appended = 2; progress.tracks[0].length = Int64(stored.count)
            let response = SegmentReply(body: bytes, declared: bytes.count)
            let engine = StreamTransfer(plan: plan, progress: progress, http: response, spools: [FrozenSpool(stored)],
                                        connections: 2, recording: nil, refresh: { _,_ in nil }, persist: { _, _ in XCTFail("Modified old plan") }, report: { _ in })
            let accepted = try await engine.matchesSaved(legacyTracksOnly: true)
            XCTAssertEqual(accepted, !changed)
            XCTAssertEqual(response.requests.count, 1); XCTAssertNil(response.requests.first?.value(forHTTPHeaderField: "Range"))
        }
    }

    func testSyntheticConditionalRangeRejectsReplacementEvenWhenItIsTheSameLength() async throws {
        var slice = StreamPlanPiece(url: url, range: .init(offset: 2, length: 2), key: nil, sequence: 1, isInit: false, region: 0, duration: 1)
        slice.rangeCondition = "\"v1\""; slice.resourceLength = 8
        let plan = StreamPlan(format: .dash, source: url, tracks: [.init(role: .main, pieces: [slice])], keys: [], live: false, duration: 1, quality: nil)
        for (status, span, tag, accepts) in [(206, "bytes 2-3/8", "\"v1\"", true), (200, "", "\"v1\"", false),
                                             (206, "bytes 2-3/9", "\"v1\"", false), (206, "bytes 2-3/8", "\"v2\"", false)] {
            let reply = SegmentReply(body: Data([2, 3]), declared: 2, status: status, extra: ["ETag": tag, "Content-Range": span])
            let engine = StreamTransfer(plan: plan, progress: .init(tracks: 1), http: reply, spools: [FrozenSpool(Data())],
                                        connections: 2, recording: nil, refresh: { _, _ in nil }, persist: { _,_ in }, report: { _ in })
            do { let received = try await engine.fetch(slice, limit: 100); XCTAssertTrue(accepts); XCTAssertEqual(received, Data([2,3])) }
            catch { XCTAssertFalse(accepts); XCTAssertTrue(error is FileChanged) }
            XCTAssertEqual(reply.requests.first?.value(forHTTPHeaderField: "If-Range"), "\"v1\"")
        }
    }

    func testMalformedStreamIndexesAndOffsetsFailBeforeAnySpoolMutation() async throws {
        let okay = StreamPlanPiece(url: url, range: nil, key: nil, sequence: 0, isInit: true, region: 0, duration: 1)
        for bad in 0..<5 {
            var piece = okay
            switch bad {
            case 0: piece.key = Int.max
            case 1: piece.region = -1
            case 2: piece.range = .init(offset: Int64.max, length: 8)
            case 3: piece.duration = .infinity
            default: piece.wholeResource = true
            }
            let plan = StreamPlan(format: .hls, source: url, tracks: [.init(role: .main, pieces: [piece])], keys: [], live: false, duration: nil, quality: nil)
            // The download center calls this same gate before opening any private/public spool.
            XCTAssertThrowsError(try StreamTransfer.validateInput(plan: plan, progress: .init(tracks: 1)))
            let reply = SegmentReply(body: Data(), declared: 0)
            let engine = StreamTransfer(plan: plan, progress: .init(tracks: 1), http: reply, spools: [FrozenSpool(Data())],
                                        connections: 1, recording: nil, refresh: { _, _ in nil }, persist: { _,_ in XCTFail("Wrote a bad checkpoint") }, report: { _ in })
            do { _ = try await engine.run(); XCTFail("Accepted case \(bad)") } catch {}
            XCTAssertTrue(reply.requests.isEmpty)
        }
    }

    func testPackedAudioLargeArtworkCannotSupplyATimestampAndARealPrivateFrameCan() throws {
        func size(_ n: Int) -> [UInt8] { [21,14,7,0].map { UInt8(n >> $0 & 0x7f) } }
        func frame(_ id: String, _ bytes: Data) -> Data { Data(id.utf8) + Data(size(bytes.count) + [0,0]) + bytes }
        func owner(_ n: UInt64) -> Data {
            Data("com.apple.streaming.transportStreamTimestamp".utf8) + Data([0]) +
            Data(stride(from: 56, through: 0, by: -8).map { UInt8(truncatingIfNeeded: n >> UInt64($0)) })
        }
        let adts = Data([0xff,0xf1,0x50,0x80,0x01,0x7f,0xfc,0,0,0,0]) // 44.1 kHz, eleven bytes
        let art = frame("APIC", owner(123) + Data(repeating: 8, count: 131_021))
        let actual = frame("PRIV", owner(900_000))
        for (metadata, wanted) in [(art + actual, Int64(441_000)), (art, Int64(0))] {
            let header = Data([0x49,0x44,0x33,4,0,0] + size(metadata.count))
            XCTAssertEqual(try PackedAudioSource(DataByteSource(header + metadata + adts)).next()?.dts, wanted)
        }
        let truncated = Data([0x49,0x44,0x33,4,0,0] + size(500_000)) + art
        XCTAssertThrowsError(try PackedAudioSource(DataByteSource(truncated)).next())
    }

    private let validTrack = #"{"headers":[{"info":{"container":"mp4","width":400,"height":720,"video":true,"audio":false},"offset":0,"length":5}],"segments":[{"header":0,"offset":5,"length":3,"start":0,"end":1}],"length":8,"current":0}"#
    private func capture(_ track: String, group: Int = 0) -> Data {
        Data("{\"groups\":[{\"duration\":5,\"live\":false}],\"slots\":[{\"group\":\(group),\"sound\":false,\"track\":\(track)}]}".utf8)
    }

    func testCaptureJournalRejectsDanglingGroupsHeadersAndSpoolExtentsBeforeRendering() throws {
        let decoder = JSONDecoder()
        let good = try decoder.decode(CaptureState.self, from: capture(validTrack))
        XCTAssertEqual(good.bytes, 8); XCTAssertEqual(good.main, 0); XCTAssertEqual(good.seconds, 1)
        let recovered = try decoder.decode(CaptureState.self, from: JSONEncoder().encode(good))
        XCTAssertEqual(recovered.info?.height, 720)
        for group in [-1, 1, Int.max] {
            XCTAssertThrowsError(try decoder.decode(CaptureState.self, from: capture(validTrack, group: group)))
        }
        for (before, after) in [(#""current":0"#, #""current":-1"#), (#""header":0"#, #""header":1"#),
                                (#""offset":5"#, #""offset":4"#), (#""offset":5"#, #""offset":6"#),
                                (#""length":8"#, #""length":7"#), (#""length":3"#, #""length":9223372036854775807"#)] {
            XCTAssertThrowsError(try decoder.decode(CaptureState.self, from: capture(validTrack.replacingOccurrences(of: before, with: after))))
        }
    }

    func testPageReportsOverCapacityWithoutDiscardingOrCompletingItsPreviousSpool() async throws {
        let restored = try JSONDecoder().decode(CaptureState.self, from: capture(validTrack))
        let collector = PlayerCollector(state: restored, open: { _,_ in throw FMError.invalidData }, persist: { _ in }, report: { _ in })
        let reply = await collector.receive(PlayerMessage(frame: "fixture", event: "capacity"))
        XCTAssertEqual(reply.stop, true)
        do { _ = try await collector.done; XCTFail("A dropped media input was reported complete") } catch {}
        await collector.sealInput(); try await collector.save(force: true)
        let durable = await collector.durable
        XCTAssertEqual(durable.bytes, restored.bytes); XCTAssertEqual(durable.needsReplay, true)
        XCTAssertEqual(try JSONDecoder().decode(CaptureState.self, from: JSONEncoder().encode(durable)).needsReplay, true)
        await collector.close()
    }

    func testFailedAndDuplicateCaptureWritesNeverAdvanceTheSpoolIndex() throws {
        var track = try JSONDecoder().decode(CapturedTrack.self, from: Data(validTrack.utf8))
        let failure = MediaSegmenter.Piece.segment(Data([1, 2]), start: 1, end: 2)
        XCTAssertThrowsError(try track.add(failure, writing: { _ in throw CocoaError(.fileWriteOutOfSpace) }))
        XCTAssertEqual(track.length, 8); XCTAssertEqual(track.segments.count, 1)
        XCTAssertFalse(track.add(.segment(Data([4]), start: 0, end: 1), writing: { _ in XCTFail("Duplicate wrote to disk") }))
        XCTAssertTrue(track.add(failure, writing: { XCTAssertEqual($0, Data([1, 2])) }))
        XCTAssertEqual(track.length, 10); XCTAssertEqual(track.segments.count, 2)
    }
}

private struct Fixture: FileTransferTransport {
    let mime: String
    let body: Data
    func stream(_ request: URLRequest, media: Bool, receive: @escaping @Sendable (TransferHTTP.Event) -> Bool) async throws {
        guard let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": mime, "Content-Length": String(body.count)]) else { throw FMError.invalidData }
        if receive(.response(response)) { _ = receive(.data(body)) }
    }
    func fetch(_ request: URLRequest, limit: Int, media: Bool) async throws -> (Data, HTTPURLResponse) { throw FMError.invalidData }
}
private final class MemoryBlocks: BlockStore, @unchecked Sendable {
    private let lock = NSLock()
    private var data: [Int: Data]
    init(_ data: [Int: Data]) { self.data = data }
    func write(block: Int, _ bytes: Data) throws { lock.withLock { data[block] = bytes } }
    func read(block: Int, length: Int) throws -> Data? {
        lock.withLock { data[block].flatMap { $0.count < length ? nil : Data($0.prefix(length)) } }
    }
    func synchronize() throws {}
    func close() {}
}


private final class FrozenSpool: TransferSpool, Sendable {
    let bytes: Data
    init(_ bytes: Data) { self.bytes = bytes }
    var length: Int64 { Int64(bytes.count) }
    func reader() throws -> MediaByteSource { DataByteSource(bytes) }
    func append(_ data: Data) throws { XCTFail("Recheck appended"); throw FMError.invalidData }
    func truncate(to length: Int64) throws { XCTFail("Recheck truncated"); throw FMError.invalidData }
    func commit() throws -> Int64 { XCTFail("Recheck committed"); throw FMError.invalidData }
    func close() {}
}

private struct RangeReply: FileTransferTransport {
    let status: Int, headers: [String: String], body: Data
    func stream(_ request: URLRequest, media: Bool, receive: @escaping @Sendable (TransferHTTP.Event) -> Bool) async throws {
        let reply = try XCTUnwrap(HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers))
        if receive(.response(reply)) { _ = receive(.data(body)) }
    }
    func fetch(_ request: URLRequest, limit: Int, media: Bool) async throws -> (Data, HTTPURLResponse) { throw FMError.invalidData }
}

/// Production transport interface driven by small serial events. Each request is recorded separately.
private final class SegmentReply: FileTransferTransport, @unchecked Sendable {
    let body: Data, declared: Int, status: Int, extra: [String: String]
    let lock = NSLock()
    private var sent: [URLRequest] = []
    var requests: [URLRequest] { lock.withLock { sent } }
    init(body: Data, declared: Int, status: Int = 200, extra: [String: String] = [:]) {
        self.body = body; self.declared = declared; self.status = status; self.extra = extra
    }
    func stream(_ request: URLRequest, media: Bool, receive: @escaping @Sendable (TransferHTTP.Event) -> Bool) async throws {
        lock.withLock { sent.append(request) }
        var headers = extra; headers["Content-Length"] = String(declared)
        let r = try XCTUnwrap(HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers))
        guard receive(.response(r)) else { return }
        var at = body.startIndex
        while at < body.endIndex {
            let end = min(at+2048,body.endIndex)
            guard receive(.data(Data(body[at..<end]))) else { return }; at = end
        }
    }
    func fetch(_ request: URLRequest, limit: Int, media: Bool) async throws -> (Data, HTTPURLResponse) { throw FMError.invalidData }
}
