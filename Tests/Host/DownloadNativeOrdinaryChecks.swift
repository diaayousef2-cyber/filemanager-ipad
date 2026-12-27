// Five Linux-host counterparts of the app DownloadIntegrityTests ordinary-response regressions.
// Production StreamTransfer.piece, StreamInspector.metadataRange/split and DownloadPolicy
// run unchanged. Only the transport, read-only spool and assertion reporter are fixtures.
import Foundation

private func ordinaryEqual<T: Equatable>(_ got: T, _ wanted: T, _ message: String = "", line: Int = #line) {
    expect(got == wanted, "ordinary line \(line): \(message) expected \(wanted), got \(got)")
}
private func ordinaryNil<T>(_ value: T?, _ message: String = "", line: Int = #line) {
    expect(value == nil, "ordinary line \(line): \(message) expected nil")
}
private func ordinaryFalse(_ value: Bool, _ message: String = "", line: Int = #line) {
    expect(!value, "ordinary line \(line): \(message) expected false")
}

@MainActor private struct OrdinaryCases {
    // Arbitrary request identity only. All response events are created in memory.
    let url = URL(string: "http://127.0.0.1/native-ordinary-fixture")!

    private func noContentPiece(_ role: StreamTrackPlan.Role, isInit: Bool = false, range: HLSByteRange? = nil,
                                knownLength: Int64? = nil, headers: [String: String] = [:], body: Data = Data()) async throws -> Data {
        var part = StreamPlanPiece(url: url, range: range, key: nil, sequence: 0, isInit: isInit, region: 0, duration: 2)
        part.resourceLength = knownLength
        let plan = StreamPlan(format: .hls, source: url, tracks: [.init(role: role, pieces: [part])],
                              keys: [], live: false, duration: 2, quality: nil)
        let reply = OrdinaryRangeReply(status: 204, headers: headers, body: body)
        let engine = StreamTransfer(plan: plan, progress: .init(tracks: 1), http: reply, spools: [OrdinaryFrozenSpool(Data())],
                                    connections: 1, recording: nil, refresh: { _, _ in nil }, persist: { _, _ in }, report: { _ in })
        return try await engine.piece(0, 0, limit: 64)
    }

    func testNoContentMayRepresentAnEmptyOptionalSubtitleInterval() async throws {
        let plain = try await noContentPiece(.subtitle)
        ordinaryEqual(plain, Data())
        let explicitlyEmpty = try await noContentPiece(.subtitle, headers: ["Content-Length": "0"])
        ordinaryEqual(explicitlyEmpty, Data())
    }

    func testNoContentCannotStandInForRequiredOrNonemptyBytes() async {
        func refused(_ label: String, _ role: StreamTrackPlan.Role = .subtitle, isInit: Bool = false,
                     range: HLSByteRange? = nil, knownLength: Int64? = nil,
                     headers: [String: String] = [:], body: Data = Data()) async {
            do {
                _ = try await noContentPiece(role, isInit: isInit, range: range, knownLength: knownLength, headers: headers, body: body)
                expect(false, "Accepted 204 for \(label)")
            } catch { ordinaryEqual(error as? FMError, .invalidData, label) }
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
        let reply = OrdinaryRangeReply(status: 206, headers: ["Content-Range": header, "Content-Length": "4"], body: payload)
        let match = try await StreamInspector.metadataRange(url, span: 3..<7, http: reply)
        ordinaryEqual(match?.0, payload)
        // Unknown is not a known size/validator for a saved resource.
        ordinaryNil(DownloadPolicy.resourceLength(contentRange: header))
        ordinaryFalse(DownloadPolicy.contentRange(header, expected: 3..<7, total: 7))
    }

    func testUnknownTotalStillRejectsWrongIntervalsAndByteCounts() async {
        let payload = Data([3, 4, 5, 6])
        func refused(_ header: String, body: Data, length: String? = nil, shortBody: Bool = false) async {
            var fields = ["Content-Range": header]
            fields["Content-Length"] = length
            let reply = OrdinaryRangeReply(status: 206, headers: fields, body: body)
            do {
                _ = try await StreamInspector.metadataRange(url, span: 3..<7, http: reply)
                expect(false, "Accepted \(header), header length \(length ?? "absent"), actual bytes \(body.count)")
            } catch {
                if shortBody { ordinaryEqual(error as? TransferInterruption, .shortBody, header) }
                else { ordinaryEqual(error as? FMError, .invalidData, header) }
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
        ordinaryNil(DownloadPolicy.resourceLength(contentRange: "bytes 3-6/*"))
        ordinaryFalse(DownloadPolicy.contentRange("bytes 3-6/*", expected: 3..<7, total: 7))
    }

    func testLongDASHPaddedUnknownTotalKeepsOneWholeUnversionedTrack() async throws {
        let original = StreamPlanPiece(url: url, range: nil, key: nil, sequence: 2, isInit: false, region: 0, duration: 90)
        let reply = OrdinaryRangeReply(status: 206, headers: ["Content-Range": "bytes 000-000/*", "Content-Length": "1"], body: Data([0x42]))
        let pieces = try await StreamInspector.split([original], http: reply)
        var expected = original; expected.wholeResource = true
        ordinaryEqual(pieces, [expected], "A one-byte sizing probe is not an extent or a ranged payload.")
    }
}

private final class OrdinaryFrozenSpool: TransferSpool, Sendable {
    let bytes: Data
    init(_ bytes: Data) { self.bytes = bytes }
    var length: Int64 { Int64(bytes.count) }
    func reader() throws -> MediaByteSource { DataByteSource(bytes) }
    func append(_ data: Data) throws { expect(false, "Recheck appended"); throw FMError.invalidData }
    func truncate(to length: Int64) throws { expect(false, "Recheck truncated"); throw FMError.invalidData }
    func commit() throws -> Int64 { expect(false, "Recheck committed"); throw FMError.invalidData }
    func close() {}
}

private struct OrdinaryRangeReply: FileTransferTransport {
    let status: Int, headers: [String: String], body: Data
    func stream(_ request: URLRequest, media: Bool, receive: @escaping @Sendable (TransferHTTP.Event) -> Bool) async throws {
        let reply = try XCTUnwrap(HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers))
        if receive(.response(reply)) { _ = receive(.data(body)) }
    }
    func fetch(_ request: URLRequest, limit: Int, media: Bool) async throws -> (Data, HTTPURLResponse) { throw FMError.invalidData }
}

/// One entry per XCTest, even on the red run: a thrown positive must not hide later controls.
@MainActor func nativeOrdinaryChecks() async {
    let suite = OrdinaryCases()
    func run(_ name: String, _ body: @MainActor () async throws -> Void) async {
        let start = printLock.withLock { (checks, failures) }
        do { try await body() } catch { expect(false, "\(name): unexpected error: \(error)") }
        if printLock.withLock({ checks == start.0 }) { expect(false, "\(name): no assertions ran") }
        let result = printLock.withLock { (checks - start.0, failures - start.1) }
        note("NATIVE_ORDINARY \(result.1 == 0 ? "PASS" : "FAIL") \(name) checks=\(result.0) failures=\(result.1)")
    }
    await run("testNoContentMayRepresentAnEmptyOptionalSubtitleInterval") { try await suite.testNoContentMayRepresentAnEmptyOptionalSubtitleInterval() }
    await run("testNoContentCannotStandInForRequiredOrNonemptyBytes") { await suite.testNoContentCannotStandInForRequiredOrNonemptyBytes() }
    await run("testPaddedUnknownTotalAdmitsAnExactByteRange") { try await suite.testPaddedUnknownTotalAdmitsAnExactByteRange() }
    await run("testUnknownTotalStillRejectsWrongIntervalsAndByteCounts") { await suite.testUnknownTotalStillRejectsWrongIntervalsAndByteCounts() }
    await run("testLongDASHPaddedUnknownTotalKeepsOneWholeUnversionedTrack") { try await suite.testLongDASHPaddedUnknownTotalKeepsOneWholeUnversionedTrack() }
}
