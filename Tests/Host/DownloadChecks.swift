// The download center and its engines (App/Downloads), compiled with the real vault and public store and run
// against Tests/Host/download_server.py, which drops connections, answers wrong ranges, changes files, throttles,
// expires links and so on. scripts/host-swift-check.py --only downloads [--part NAME].
import Foundation

nonisolated(unsafe) var failures = 0, checks = 0
let printLock = NSLock()
func expect(_ condition: Bool, _ message: @autoclosure () -> String) {
    printLock.withLock {
        checks += 1
        if !condition { failures += 1; print("FAIL: " + message()) }
    }
}
func note(_ text: String) { printLock.withLock { print(text) } }

struct Random {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func int(_ range: ClosedRange<Int>) -> Int { range.lowerBound + Int(next() % UInt64(range.count)) }
    mutating func pick<T>(_ values: [T]) -> T { values[int(0...values.count - 1)] }
}

/// The server's side of the checks.
enum Server {
    static let base = ProcessInfo.processInfo.environment["FM_SERVER"] ?? "http://127.0.0.1:8766"
    static func file(_ key: String, _ size: Int, seed: Int = 1, _ more: String = "") -> URL {
        URL(string: "\(base)/file?key=\(key)&size=\(size)&seed=\(seed)" + (more.isEmpty ? "" : "&" + more))!
    }
    static func hls(_ name: String, _ more: String = "") -> URL { URL(string: "\(base)/hls/\(name)?key=\(UUID().uuidString)" + (more.isEmpty ? "" : "&" + more))! }

    private static let words: [UInt32] = (0..<65_536).map { UInt32(truncatingIfNeeded: UInt64($0) &* 2_654_435_761) ^ UInt32($0 >> 5) }
    /// The bytes of a file (`content` in download_server.py).
    static func bytes(_ size: Int, seed: Int = 1) -> Data {
        var data = Data(capacity: size + 262_144), step: UInt64 = 0
        while data.count < size {
            let mix = UInt32(truncatingIfNeeded: (UInt64(seed) &* 0x9E37_79B1) ^ (step &* 0x85EB_CA6B))
            let block = words.map { ($0 ^ mix).littleEndian }
            block.withUnsafeBytes { data.append(contentsOf: $0) }
            step += 1
        }
        return data.prefix(size)
    }
    struct Stats: Decodable { var requests: Int, peak: Int, bytes: Int64, ranges: [String] }
    static func stats(_ key: String) async throws -> Stats {
        let (data, _) = try await http().fetch(URLRequest(url: URL(string: "\(base)/stats?key=\(key)")!), limit: 1 << 20)
        return try JSONDecoder().decode(Stats.self, from: data)
    }
    static func http(_ connections: Int = 8, limiters: [RateLimiter] = [], login: DownloadLogin? = nil) -> TransferHTTP {
        TransferHTTP(identity: .init(cookies: [], context: DownloadContext(), login: login, loginOrigin: URL(string: base)), connections: connections, limiters: limiters)
    }
}

/// Blocks in memory.
final class MemoryStore: BlockStore, @unchecked Sendable {
    private let lock = NSLock()
    private var blocks: [Int: Data] = [:]
    var failAfter: Int?
    func write(block: Int, _ data: Data) throws {
        try lock.withLock {
            if let left = failAfter { if left <= 0 { throw CocoaError(.fileWriteOutOfSpace) }; failAfter = left - 1 }
            blocks[block] = data
        }
    }
    func read(block: Int, length: Int) throws -> Data? { lock.withLock { blocks[block].flatMap { $0.count >= length ? $0.prefix(length) : nil } } }
    func synchronize() throws {}
    func close() {}
    func damage(_ block: Int) { lock.withLock { if var data = blocks[block] { data[data.startIndex + 10] ^= 0xFF; blocks[block] = data } } }
    func content(_ size: Int) -> Data {
        lock.withLock {
            var data = Data(capacity: size)
            for index in 0..<((size + Int(BlockMap.size) - 1) / Int(BlockMap.size)) { data.append(blocks[index] ?? Data()) }
            return data
        }
    }
}

final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { get { lock.withLock { stored } } set { lock.withLock { stored = newValue } } }
}

@main struct DownloadChecks {
    static let parts: [(name: String, run: @Sendable (UInt64, Int) async throws -> Void)] = [
        ("logic", { seed, cases in try logicChecks(seed: seed, cases: cases) }),
        ("engine", { _, _ in try await engineChecks() }),
        ("limits", { _, _ in for _ in 0..<8 { try await limitChecks(UUID().uuidString) } }),
        ("resume", { seed, _ in try await resumeChecks(seed: seed) }),
        ("center", { _, _ in try await centerChecks() }),
        ("streams", { _, _ in try await streamChecks() }),
        ("saving", { _, _ in try await savingChecks() }),
        ("pages", { _, _ in try await pageChecks() }),
    ]
    static func main() async {
        setvbuf(stdout, nil, _IONBF, 0)
        let arguments = CommandLine.arguments
        let seed = arguments.count > 1 ? UInt64(arguments[1].replacingOccurrences(of: "0x", with: ""), radix: 16) ?? 1 : 1
        let cases = arguments.count > 2 ? Int(arguments[2]) ?? 5_000 : 5_000
        let wanted = arguments.count > 3 ? arguments[3] : ""
        if wanted == "parts" { print(parts.map(\.name).joined(separator: "\n")); return }
        if wanted == "speed" { do { try await speedBench() } catch { print("speed: \(error)") }; return }
        if wanted == "sites" {
            do { try await siteChecks() } catch { expect(false, "sites: \(error)") }
            print("SITES tried=\(checks) failed=\(failures)"); exit(checks > 0 && failures == 0 ? 0 : 1)
        }
        if wanted == "trace" { try? await trace(); return }
        for part in parts where wanted.isEmpty || part.name == wanted {
            do { try await part.run(seed, cases) } catch { expect(false, "\(part.name): \(error)") }
        }
        guard checks > 0 else {
            print("DOWNLOAD_CHECKS not run: no checks matched the selected part or FM_SECTION")
            exit(2)
        }
        print("DOWNLOAD_CHECKS \(failures == 0 ? "passed" : "FAILED") checks=\(checks) failures=\(failures)")
        exit(failures == 0 ? 0 : 1)
    }
}
