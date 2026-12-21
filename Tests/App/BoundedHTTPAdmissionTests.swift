import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
import FileManagerCore
@testable import FileManager

/// In-process, controllable transport. An unadmitted request never reaches startLoading.
private final class AdmissionProtocol: URLProtocol {
    private final class Registry: @unchecked Sendable {
        private let lock = NSLock()
        private var held: [URL: AdmissionProtocol] = [:]
        func register(_ loader: AdmissionProtocol, at url: URL) { lock.withLock { held[url] = loader } }
        func contains(_ url: URL) -> Bool { lock.withLock { held[url] != nil } }
        func take(_ url: URL) -> AdmissionProtocol? { lock.withLock { held.removeValue(forKey: url) } }
    }
    private static let registry = Registry()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { if let url = request.url { Self.registry.register(self, at: url) } }
    override func stopLoading() { if let url = request.url { _ = Self.registry.take(url) } }
    static func started(_ url: URL) -> Bool { registry.contains(url) }
    static func finish(_ url: URL, bytes: [UInt8], length: Int? = nil) throws {
        let loader = try XCTUnwrap(registry.take(url))
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                                      headerFields: length.map { ["Content-Length": String($0)] } ?? [:]))
        loader.client?.urlProtocol(loader, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !bytes.isEmpty { loader.client?.urlProtocol(loader, didLoad: Data(bytes)) }
        loader.client?.urlProtocolDidFinishLoading(loader)
    }
    static func fail(_ url: URL) throws {
        let loader = try XCTUnwrap(registry.take(url))
        loader.client?.urlProtocol(loader, didFailWithError: URLError(.badServerResponse))
    }
}

@MainActor final class BoundedHTTPAdmissionTests: XCTestCase {
    private enum WaitError: Error { case timedOut }
    private func eventually(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !predicate() {
            guard ContinuousClock.now < deadline else { throw WaitError.timedOut }
            try await Task.sleep(for: .milliseconds(1))
        }
    }
    private func makeClient(_ gate: HTTPBodyAdmission) -> BoundedHTTPClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AdmissionProtocol.self]
        return BoundedHTTPClient(cookies: [], configuration: config, admission: gate)
    }
    private func url(_ host: String) -> URL { URL(string: "https://\(host).example/\(UUID())")! }

    func testAcrossClientsDoesNotStartUnadmittedRequestsAndReleasesErrors() async throws {
        let gate = HTTPBodyAdmission(bytes: 10, jobs: 2), a = makeClient(gate), b = makeClient(gate)
        defer { a.close(); b.close() }
        let first = url("a"), large = url("b"), small = url("c"), probe = url("d")
        let t1 = Task { try await a.fetch(URLRequest(url: first), maximum: 7).0 }
        try await eventually { AdmissionProtocol.started(first) }
        let t2 = Task { try await b.image(URLRequest(url: large), maximum: 8, cookies: [], context: DownloadContext()).0 }
        try await eventually { gate.occupancy.waiting == 1 }
        let t3 = Task { try await b.prefix(URLRequest(url: small), count: 3).0 }
        try await eventually { AdmissionProtocol.started(small) }
        XCTAssertFalse(AdmissionProtocol.started(large))
        XCTAssertEqual(gate.occupancy.bytes, 10); XCTAssertEqual(gate.occupancy.requests, 2)
        try AdmissionProtocol.finish(small, bytes: [1, 2, 3, 4, 5])
        let fragment = try await t3.value
        XCTAssertEqual(fragment, Data([1, 2, 3]))
        try AdmissionProtocol.fail(first)
        do { _ = try await t1.value; XCTFail("transport failure was swallowed") } catch {}
        try await eventually { AdmissionProtocol.started(large) }

        var head = URLRequest(url: probe); head.httpMethod = "HEAD"
        let metadata = Task { try await a.fetch(head, maximum: 10) }
        try await eventually { AdmissionProtocol.started(probe) }
        XCTAssertEqual(gate.occupancy.bytes, 8); XCTAssertEqual(gate.occupancy.requests, 2)
        try AdmissionProtocol.finish(probe, bytes: [], length: 5_000)
        let (body, reply) = try await metadata.value
        XCTAssertTrue(body.isEmpty); XCTAssertEqual(reply.expectedContentLength, 5_000)
        // No length was advertised; the data delegate must enforce the bound even here.
        try AdmissionProtocol.finish(large, bytes: Array(repeating: 7, count: 9))
        do { _ = try await t2.value; XCTFail("oversize image accepted") }
        catch { XCTAssertEqual(error as? FMError, .tooLarge) }
        XCTAssertEqual(gate.occupancy.requests, 0); XCTAssertEqual(gate.occupancy.bytes, 0)
    }

    func testClosingOneClientDropsItsQueuedRequestsWithoutWaitingForAnotherHost() async throws {
        let gate = HTTPBodyAdmission(bytes: 10, jobs: 1), a = makeClient(gate), b = makeClient(gate)
        defer { a.close(); b.close() }
        let one = url("one"), two = url("two"), three = url("three")
        let running = Task { try await a.fetch(URLRequest(url: one), maximum: 10).0 }
        try await eventually { AdmissionProtocol.started(one) }
        let queued = Task { try await b.fetch(URLRequest(url: two), maximum: 1).0 }
        try await eventually { gate.occupancy.waiting == 1 }
        b.close()
        do { _ = try await queued.value; XCTFail("closed client accepted a pending request") }
        catch { XCTAssertTrue(error is CancellationError) }
        let cancelled = Task { try await a.fetch(URLRequest(url: three), maximum: 10).0 }
        try await eventually { gate.occupancy.waiting == 1 }
        cancelled.cancel()
        do { _ = try await cancelled.value; XCTFail("cancelled waiter ran") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertFalse(AdmissionProtocol.started(two)); XCTAssertFalse(AdmissionProtocol.started(three))
        XCTAssertEqual(gate.occupancy.bytes, 10); XCTAssertEqual(gate.occupancy.waiting, 0)
        try AdmissionProtocol.finish(one, bytes: [8, 9])
        let result = try await running.value
        XCTAssertEqual(result, Data([8, 9]))
        XCTAssertEqual(gate.occupancy.requests, 0)
    }

    func testCancellingAnActiveBodyUnblocksAnIndependentClient() async throws {
        let gate = HTTPBodyAdmission(bytes: 10, jobs: 1), a = makeClient(gate), b = makeClient(gate)
        defer { a.close(); b.close() }
        let first = url("cancel"), second = url("continue")
        let active = Task { try await a.fetch(URLRequest(url: first), maximum: 10) }
        try await eventually { AdmissionProtocol.started(first) }
        let waiting = Task { try await b.fetch(URLRequest(url: second), maximum: 10) }
        try await eventually { gate.occupancy.waiting == 1 }
        active.cancel()
        do { _ = try await active.value; XCTFail("running cancellation ignored") }
        catch { XCTAssertTrue(error is CancellationError || (error as? URLError)?.code == .cancelled) }
        try await eventually { AdmissionProtocol.started(second) }
        try AdmissionProtocol.finish(second, bytes: [42])
        let result = try await waiting.value.0
        XCTAssertEqual(result, Data([42]))
        XCTAssertEqual(gate.occupancy.requests, 0); XCTAssertEqual(gate.occupancy.waiting, 0)
    }

    func testMixedConcurrentReservationsNeverOversubscribe() async throws {
        let gate = HTTPBodyAdmission(bytes: 97, jobs: 7), scope = HTTPBodyAdmission.Scope()
        defer { gate.close(scope) }
        // 1,152 mixed-size requests, including 0-byte HEAD-like work. Use real concurrent tasks.
        let admitted = try await withThrowingTaskGroup(of: Bool.self) { group in
            for lane in 0..<48 {
                group.addTask {
                    for turn in 0..<24 {
                        let cost = (lane * 19 + turn * 17) % 68, id = UUID()
                        try await gate.acquire(id, cost: cost, scope: scope)
                        let totals = gate.occupancy
                        await Task.yield()
                        gate.release(id)
                        if !(1...7).contains(totals.requests) || totals.bytes > 97 || totals.bytes < cost { return false }
                    }
                    return true
                }
            }
            var valid = true
            for try await outcome in group { if !outcome { valid = false } }
            return valid
        }
        XCTAssertTrue(admitted)
        XCTAssertEqual(gate.occupancy.requests, 0); XCTAssertEqual(gate.occupancy.bytes, 0)
        XCTAssertEqual(gate.occupancy.waiting, 0)
    }

    func testLargeBodyCannotStarveAndQueueOverflowNeverReserves() async throws {
        let gate = HTTPBodyAdmission(bytes: 10, jobs: 2, queueLimit: 2), scope = HTTPBodyAdmission.Scope()
        defer { gate.close(scope) }
        let first = UUID(), large = UUID(), fifth = UUID()
        try await gate.acquire(first, cost: 7, scope: scope)
        let waiting = Task { try await gate.acquire(large, cost: 8, scope: scope) }
        try await eventually { gate.occupancy.waiting == 1 }
        for _ in 0..<4 {
            let small = UUID()
            try await gate.acquire(small, cost: 3, scope: scope)
            XCTAssertEqual(gate.occupancy.bytes, 10); gate.release(small)
        }
        let notForever = Task { try await gate.acquire(fifth, cost: 3, scope: scope) }
        try await eventually { gate.occupancy.waiting == 2 }
        do { try await gate.acquire(UUID(), cost: 0, scope: scope); XCTFail("unbounded queue") }
        catch { if case .unsupported = error as? FMError {} else { XCTFail("unexpected \(error)") } }
        gate.release(first); try await waiting.value
        XCTAssertEqual(gate.occupancy.bytes, 8); XCTAssertEqual(gate.occupancy.waiting, 1)
        gate.release(large); try await notForever.value
        XCTAssertEqual(gate.occupancy.bytes, 3)
        gate.release(fifth); gate.release(fifth)
        XCTAssertEqual(gate.occupancy.requests, 0); XCTAssertEqual(gate.occupancy.bytes, 0)
    }
}
