import Foundation
import FileManagerCore

/// Bounds the bytes admitted to the reorder queue before any network bodies are retained.
/// These are payload limits, not a claim about the framework's total RSS.
struct StreamInputLimits: Sendable {
    static let standard = Self(piece: 16 << 20, pool: 96 << 20, exceptional: 512 << 20)
    let piece: Int
    let pool: Int
    let exceptional: Int
    init(piece: Int, pool: Int, exceptional: Int) {
        precondition(piece > 0 && piece <= pool && piece <= exceptional && exceptional <= 512 << 20)
        self.piece = piece; self.pool = pool; self.exceptional = exceptional
    }
}

/// Signals the scheduler to try just this piece on the oversized path, always at the
/// append frontier. Nothing from an insufficient reservation has been written to the spool.
struct StreamBodyNeedsRoom: Error {}

/// The server answered, with nothing in it: some do for a part they lost, and for a stretch without subtitles.
struct StreamBodyEmpty: Error {}

/// The server's answer does not fit the question. Another try usually gets a proper one, so it never ends a
/// download at once.
struct StreamAnswerMismatch: LocalizedError {
    let reason: String
    var errorDescription: String? { "The server’s answer does not fit what was asked: \(reason)." }
}

/// Handles an HTTP body as a window. A server ignoring Range can send a huge prefix;
/// count and discard it on arrival, never accumulate it for a later subdata() copy.
struct StreamBodyWindow {
    let requested: Range<Int64>?
    let limit: Int
    let maximum: Int
    private(set) var data = Data()
    private var skip: Int64 = 0
    private var expected: Int64?
    private var earlyStop = false
    private var accepted = false
    /// The server sent less than was asked for: what is still to be fetched, once this body is complete.
    private(set) var rest: Range<Int64>?

    init(requested: Range<Int64>?, limit: Int, maximum: Int) {
        self.requested = requested; self.limit = limit; self.maximum = maximum
    }

    static func range(_ value: HLSByteRange?) throws -> Range<Int64>? {
        guard let value else { return nil }
        guard value.offset >= 0, value.length > 0, value.length <= DownloadPolicy.maximum,
              value.offset <= DownloadPolicy.maximum - value.length else { throw FMError.invalidData }
        return value.offset..<(value.offset + value.length)
    }

    mutating func begin(_ response: HTTPURLResponse, allowsNoContent: Bool = false) throws {
        guard !accepted else { throw StreamAnswerMismatch(reason: "two answers") }
        guard (200..<300).contains(response.statusCode) else {
            throw HTTPStatusError(status: response.statusCode, retryAfter: TransferHTTP.retryAfter(response))
        }
        let encoding = (response.value(forHTTPHeaderField: "Content-Encoding") ?? "").lowercased()
        let identity = encoding.isEmpty || encoding == "identity"
        let length = identity && response.expectedContentLength >= 0 ? response.expectedContentLength : nil
        let header = response.value(forHTTPHeaderField: "Content-Range")
        if let requested {
            guard identity else { throw StreamAnswerMismatch(reason: "a part of a compressed file (\(encoding))") }
            expected = requested.upperBound - requested.lowerBound
            switch response.statusCode {
            case 206:
                guard let header, let answer = DownloadPolicy.responseInterval(header) else { throw StreamAnswerMismatch(reason: "a part without its place (\(header?.prefix(64) ?? "none"))") }
                let span = answer.bytes
                guard length == nil || length == span.upperBound - span.lowerBound else { throw StreamAnswerMismatch(reason: "\(length ?? 0) bytes for \(header.prefix(64))") }
                if span == requested { break }
                guard span.lowerBound <= requested.lowerBound, span.upperBound > requested.lowerBound,
                      span.lowerBound == requested.lowerBound || span.upperBound >= requested.upperBound else {
                    throw StreamAnswerMismatch(reason: "\(header.prefix(64)) instead of \(requested.lowerBound)-\(requested.upperBound - 1)")
                }
                skip = requested.lowerBound - span.lowerBound
                if span.upperBound >= requested.upperBound { earlyStop = true }
                else {
                    // A server may send a part in several goes (RFC 9110 §15.3.7). One that ends with its file has no more.
                    expected = span.upperBound - span.lowerBound
                    if answer.total != span.upperBound { rest = span.upperBound..<requested.upperBound }
                }
            case 200:
                // Some send just the part and call it the whole.
                if let length, length == expected, length < requested.upperBound { break }
                if let length, length < requested.upperBound { throw TransferInterruption.shortBody }
                skip = requested.lowerBound; earlyStop = true
            default: throw StreamAnswerMismatch(reason: "HTTP \(response.statusCode)")
            }
        } else if response.statusCode == 204, allowsNoContent {
            // An un-ranged subtitle interval can explicitly have no cues. Wait for EOF:
            // consume() must still reject any payload delivered after these headers.
            let declared = response.value(forHTTPHeaderField: "Content-Length") ?? "0"
            guard response.value(forHTTPHeaderField: "Content-Range") == nil,
                  !declared.isEmpty, declared.utf8.allSatisfy({ $0 == 48 }) else { throw FMError.invalidData }
            expected = 0; accepted = true; return
        } else {
            // Nobody asked for a part: it is the whole, or the beginning of it.
            if response.statusCode == 206, let header {
                guard let answer = DownloadPolicy.responseInterval(header), answer.bytes.lowerBound == 0 else { throw StreamAnswerMismatch(reason: "\(header.prefix(64)) instead of the whole file") }
                if let total = answer.total, total > answer.bytes.upperBound { rest = answer.bytes.upperBound..<total }
            } else {
                guard [200, 203, 206].contains(response.statusCode) else { throw StreamAnswerMismatch(reason: "HTTP \(response.statusCode)") }
            }
            expected = length
        }
        if let expected {
            guard expected > 0 else { throw StreamBodyEmpty() }
            try check(expected)
            // An advertised length is not proof the bytes will arrive.
            data.reserveCapacity(Int(min(expected, 1 << 20)))
        }
        accepted = true
    }

    private func check(_ count: Int64) throws {
        guard count <= Int64(maximum) else { throw FMError.tooLarge }
        guard count <= Int64(limit) else { throw StreamBodyNeedsRoom() }
    }

    /// False means a 200 ignored Range and the desired window is complete.
    mutating func consume(_ chunk: Data) throws -> Bool {
        guard accepted else { throw StreamAnswerMismatch(reason: "bytes before an answer") }
        var start = chunk.startIndex
        let discarded = Int(min(skip, Int64(chunk.count)))
        skip -= Int64(discarded); start += discarded
        guard start < chunk.endIndex else { return true }
        var count = chunk.endIndex - start
        if let expected {
            let remaining = Int(expected) - data.count
            if earlyStop { count = min(remaining, count) }
            else if count > remaining {
                // Hosts that wrap a file in something else announce its length without the wrapping.
                guard requested == nil, rest == nil else { throw StreamAnswerMismatch(reason: "more bytes than announced") }
                self.expected = nil
            }
        }
        try check(Int64(data.count) + Int64(count))
        if start == chunk.startIndex && count == chunk.count { data.append(chunk) }
        else { data.append(contentsOf: chunk[start..<(start + count)]) }
        return !(earlyStop && expected == Int64(data.count))
    }

    func finish() throws -> Data {
        if accepted, data.isEmpty, expected == nil || expected == 0 { throw StreamBodyEmpty() }
        guard accepted, !data.isEmpty, skip == 0, expected == nil || expected == Int64(data.count) else { throw TransferInterruption.shortBody }
        return data
    }
}

/// At most one oversized media body across the whole app. Hold its lane through append,
/// not just network completion, so a finished large body cannot wait behind another one.
actor StreamOversizeLane {
    static let shared = StreamOversizeLane()
    private var busy = false
    private var pending: [(UUID, CheckedContinuation<Void, Error>)] = []

    func perform(_ work: @Sendable () async throws -> Void) async throws { try await withResult(work) }
    func withResult<T: Sendable>(_ work: @Sendable () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        if busy {
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                    else { pending.append((id, continuation)) }
                }
            } onCancel: { Task { await self.cancel(id) } }
        } else { busy = true }
        defer {
            if pending.isEmpty { busy = false }
            else { pending.removeFirst().1.resume() }
        }
        try Task.checkCancellation()
        return try await work()
    }

    private func cancel(_ id: UUID) {
        guard let index = pending.firstIndex(where: { $0.0 == id }) else { return }
        pending.remove(at: index).1.resume(throwing: CancellationError())
    }
}
