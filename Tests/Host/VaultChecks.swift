// Host checks for the private library, compiled together with the real vault sources by
// scripts/host-swift-check.py (same module, so internal types are reachable) against
// swift-crypto. Arguments: seed (hex) and fuzz case count.
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Deterministic generator (SplitMix64) so every failure can be replayed from its seed.
struct Random: RandomNumberGenerator {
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
    mutating func chance(_ percent: Int) -> Bool { int(0...99) < percent }
}

nonisolated(unsafe) var failures = 0
func expect(_ condition: Bool, _ message: @autoclosure () -> String) {
    if !condition {
        failures += 1
        if failures <= 40 { print("FAIL: " + message()) }
    }
}
func expectError(_ message: String, _ matches: (Error) -> Bool = { _ in true }, _ body: () async throws -> Void) async {
    do { try await body(); expect(false, message + ": no error") }
    catch { expect(matches(error), message + ": unexpected \(error)") }
}
func valid(_ name: String) -> Bool { (try? PathPolicy.filename(name)) != nil }
func ok<T>(_ message: String, _ body: () async throws -> T) async -> T? {
    do { return try await body() } catch { expect(false, message + ": \(error)"); return nil }
}

@main
struct VaultChecks {
    static func main() async { exit(await run()) }

    /// Independent groups, each run as a process of its own by scripts/host-swift-check.py.
    /// `VaultChecks <seed> <cases> [group | bench | parts | write <folder>]`; without a group all of them run.
    private static let parts: [(name: String, run: (URL, UInt64, Int) async -> Void)] = [
        ("logic", { _, seed, cases in
            albumFuzz(seed: seed, steps: cases)
            passcodeChecks()
            fileSnifferChecks(seed: seed, cases: max(2_000, cases / 2))
            attemptChecks(seed: seed &+ 1)
            codecChecks(seed: seed &+ 2, cases: max(1_000, cases / 10))
            inventoryFuzz(seed: seed &+ 3, steps: max(2_000, cases / 5))
            repairFuzz(seed: seed &+ 8, cases: max(500, cases / 25))
            matcherChecks(seed: seed &+ 9, cases: max(2_000, cases / 5))
        }),
        ("scale", { _, _, _ in scaleChecks() }),
        ("flows", { base, seed, _ in
            await interopChecks(base.appendingPathComponent("interop"))
            await earlierLibraryChecks(base.appendingPathComponent("earlier"))
            await vaultFlows(base.appendingPathComponent("flows"))
            await recoveryGuardChecks(base.appendingPathComponent("session-guards"))
            await exportSessionChecks(base.appendingPathComponent("export-session"))
            spoolRecoveryChecks(base.appendingPathComponent("spool-crash"), seed: seed)
        }),
        ("threads", { base, _, _ in await importThreadChecks(base) }),
        ("busy", { base, seed, _ in await busyLibraryChecks(base, seed: seed &+ 19) }),
        ("damage", { base, seed, cases in
            await journalCrashChecks(base.appendingPathComponent("journal"))
            await safetyChecks(base.appendingPathComponent("safety"))
            await compactionChecks(base.appendingPathComponent("compaction"))
            await largeSnapshotChecks(base.appendingPathComponent("streamed-snapshot"))
            await crashFuzz(base.appendingPathComponent("crash"), seed: seed &+ 5, rounds: max(48, cases / 700))
        }),
        ("kill", { base, seed, _ in await stepChecks(base, endings: [.kill], seed: seed &+ 10) }),
        ("power", { base, seed, _ in await stepChecks(base, endings: [.power, .power], seed: seed &+ 11) }),
        ("space", { base, seed, _ in await stepChecks(base, endings: [.fullDisk], seed: seed &+ 12) }),
        ("cancel", { base, seed, _ in await stepChecks(base, endings: [.cancel], seed: seed &+ 13) }),
        ("lock", { base, seed, _ in await stepChecks(base, endings: [.lock], seed: seed &+ 17) }),
        ("backups", { base, seed, _ in await backupStepChecks(base, endings: [.kill, .lock], seed: seed &+ 20) }),
        ("backups2", { base, seed, _ in await backupStepChecks(base, endings: [.power, .power], seed: seed &+ 22) }),
        ("backups3", { base, seed, _ in await backupStepChecks(base, endings: [.fullDisk, .cancel], seed: seed &+ 23) }),
        ("reopening", { base, seed, _ in await reopeningChecks(base, seed: seed &+ 21) }),
        ("cancelled", { base, seed, _ in await cancelStepChecks(base, seed: seed &+ 24) }),
        ("transfers", { base, seed, _ in await crossingStepChecks(base, endings: [.kill, .fullDisk, .cancel], seed: seed &+ 16) }),
        ("transfers2", { base, seed, _ in await crossingStepChecks(base, endings: [.power, .power, .lock], seed: seed &+ 18) }),
        ("public", { base, seed, cases in
            await publicStepChecks(base.appendingPathComponent("steps"), endings: [.kill, .power, .power, .fullDisk, .cancel], seed: seed &+ 14)
            await publicFuzz(base.appendingPathComponent("fuzz"), seed: seed &+ 15, steps: max(200, cases / 160))
        }),
        ("store", { base, seed, cases in
            await thumbnailStoreChecks(base.appendingPathComponent("thumbnails"), seed: seed &+ 7, steps: max(400, cases / 50))
            await storeFuzz(base.appendingPathComponent("fuzz"), seed: seed &+ 4, steps: max(400, cases / 60))
        }),
        ("crossings", { base, seed, cases in
            do { try await CrossingFuzz.sourceIntegrity(base: base.appendingPathComponent("source-integrity")) } catch { expect(false, "public source integrity: " + String(describing: error)) }
            do { try await CrossingFuzz.metadataIntegrity(base: base.appendingPathComponent("metadata-integrity")) } catch { expect(false, "public metadata integrity: " + String(describing: error)) }
            do { try await CrossingFuzz.destinationIntegrity(base: base.appendingPathComponent("destination-integrity")) } catch { expect(false, "public destination integrity: " + String(describing: error)) }
            for problem in await CrossingFuzz.run(base: base.appendingPathComponent("crossings"), seed: seed &+ 6, rounds: max(24, cases / 400)) { expect(false, problem) }
        }),
    ]

    // Unwind cleanup defers before terminating the process.
    private static func run() async -> Int32 {
        let arguments = CommandLine.arguments
        let seed = arguments.count > 1 ? UInt64(arguments[1].dropFirst(2), radix: 16) ?? 1 : 0x5EED_2026_1205
        let cases = arguments.count > 2 ? Int(arguments[2]) ?? 50_000 : 50_000
        let part = arguments.count > 3 ? arguments[3] : ""
        if part == "parts" { print(parts.map(\.name).joined(separator: "\n")); return 0 }
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("VaultChecks-" + String(UUID().uuidString.prefix(8)), isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        if part == "bench" { await VaultBench.run(base); return 0 }
        if part == "write", arguments.count > 4 {
            do { try await LibraryFixture.write(to: URL(fileURLWithPath: arguments[4], isDirectory: true), large: true); return 0 }
            catch { print("The library was not written: \(error)"); return 1 }
        }
        let wanted = parts.filter { part.isEmpty || $0.name == part }
        guard !wanted.isEmpty else { print("No such group: " + part); return 2 }
        // The derivation itself is checked against the Python fixture; thousands of unlocks need not wait for it.
        VaultCatalog.iterations = 100_000
        print("VAULT_CHECKS seed=0x" + String(seed, radix: 16) + " cases=\(cases) " + wanted.map(\.name).joined(separator: " "))
        for entry in wanted { await entry.run(base.appendingPathComponent(entry.name, isDirectory: true), seed, cases) }
        print(failures == 0 ? "VAULT_CHECKS passed" : "VAULT_CHECKS failed: \(failures) problem(s)")
        return failures == 0 ? 0 : 1
    }
}
