import XCTest
@testable import FileManagerCore

/// Crossings between the public area and the private library survive being killed anywhere.
final class CrossingTests: XCTestCase {
    func testKilledCrossingsResumeWithoutLossOrDuplicates() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("Crossing-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let problems = await CrossingFuzz.run(base: base, seed: 0xC2055_2026, rounds: 40)
        XCTAssert(problems.isEmpty, problems.prefix(20).joined(separator: "\n"))
    }
}
