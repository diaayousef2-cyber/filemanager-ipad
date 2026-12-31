import XCTest
@testable import FileManagerCore

final class BrowserTabMemoryTests: XCTestCase {
    private func entry(_ tab: UUID = UUID(), _ address: String = "https://a.example/", bytes: Int = 40) -> BrowserTabMemory.Entry { .init(tab: tab, address: address, state: Data(repeating: 7, count: bytes)) }

    func testComesBackOnlyForTheSamePageOfATabThatIsOpen() throws {
        let kept = entry(), moved = entry(), closed = entry()
        let memory = try XCTUnwrap(BrowserTabMemory(file: BrowserTabMemory([kept, moved, closed]).file()))
        XCTAssertEqual(memory.states(for: [(kept.tab, kept.address), (moved.tab, "https://b.example/")]), [kept.tab: kept.state])
    }
    func testStaysSmallAndPrefersTheTabsUsedLast() {
        let large = BrowserTabMemory.entryBytes, many = (0..<20).map { _ in entry(bytes: large) }
        let memory = BrowserTabMemory([entry(bytes: large + 1), entry(bytes: 0)] + many)
        XCTAssertEqual(memory.entries.count, BrowserTabMemory.totalBytes / large)
        XCTAssertEqual(Set(memory.entries.map(\.tab)), Set(many.prefix(memory.entries.count).map(\.tab)))
    }
    func testTheOrderOfUseDoesNotMakeAnotherFile() throws {
        let few = (0..<6).map { _ in entry() }
        XCTAssertEqual(try BrowserTabMemory(few).file(), try BrowserTabMemory(few.reversed()).file())
        XCTAssertEqual(BrowserTabMemory([few[0], few[0]]).entries.count, 1)
    }
    func testDamagedFilesAreNoTabs() throws {
        let whole = try BrowserTabMemory((0..<4).map { _ in entry() }).file()
        XCTAssertNil(BrowserTabMemory(file: Data())); XCTAssertNil(BrowserTabMemory(file: Data("no list".utf8)))
        var random = SystemRandomNumberGenerator()
        for _ in 0..<400 {
            var bytes = whole
            for _ in 0..<Int.random(in: 1...6, using: &random) { bytes[Int.random(in: 0..<bytes.count, using: &random)] = UInt8.random(in: 0...255, using: &random) }
            if Bool.random(using: &random) { bytes.removeLast(Int.random(in: 0..<bytes.count, using: &random)) }
            _ = BrowserTabMemory(file: bytes)?.states(for: [(UUID(), "x")])
        }
    }
}
