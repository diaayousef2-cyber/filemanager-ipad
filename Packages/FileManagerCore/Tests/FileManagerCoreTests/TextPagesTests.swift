import XCTest
@testable import FileManagerCore

/// Texts too long for the editor, in parts.
final class TextPagesTests: XCTestCase {
    func testLastPageAtMaximumReportedLengthStaysWithinTheResource() {
        // Use a logical size only; no large file or buffer is allocated.
        for bytes in [UInt64.max - 524_288, UInt64.max - 65_536, UInt64.max] {
            let pages = TextPages(bytes: bytes, head: Data())
            XCTAssertGreaterThan(pages.count, 1)
            let last = pages.window(pages.count), before = pages.window(pages.count - 1)
            XCTAssertLessThan(before.offset, last.offset)
            XCTAssertLessThanOrEqual(UInt64(before.count), bytes - before.offset)
            XCTAssertEqual(UInt64(last.count), bytes - last.offset)
            XCTAssertLessThanOrEqual(last.count, TextPages.pageBytes + 65_537)
        }
    }
    func testDenseLogKeepsPagesSmallAndPreservesEveryLine() {
        let text = String(repeating: "سطر 123 — English 😀\r\n", count: 30_000)
        let data = Data(text.utf8)
        let pages = TextPages(bytes: UInt64(data.count), head: Data(data.prefix(4_096)))
        XCTAssertGreaterThan(pages.count, 8)
        var result = ""
        for page in 1...pages.count {
            let window = pages.window(page)
            XCTAssertLessThanOrEqual(window.count, 73_729)
            let start = Int(window.offset)
            result += pages.text(page, data.subdata(in: start..<(start + window.count)))
        }
        XCTAssertEqual(result, text)
    }

    private struct Numbers: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 { state &+= 0x9E37_79B9_7F4A_7C15; var z = state; z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9; z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB; return z ^ (z >> 31) }
    }
    private func parts(_ data: Data, size: Int, reach: Int) -> [String] {
        let pages = TextPages(bytes: UInt64(data.count), head: Data(data.prefix(4_096)), size: size, reach: reach)
        return (1...pages.count).map { page in
            let window = pages.window(page)
            XCTAssertLessThanOrEqual(window.offset + UInt64(window.count), UInt64(data.count))
            return pages.text(page, data.subdata(in: Int(window.offset)..<(Int(window.offset) + window.count)))
        }
    }
    func testPartsOfALongTextJoinToTheWholeOne() {
        var random = Numbers(state: 77)
        let pieces = ["a", "word ", "é", "日本", "😀", "\n", "\r\n", "line\n", "\t", String(repeating: "x", count: 90)]
        for _ in 0..<400 {
            let text = (0..<Int.random(in: 0...260, using: &random)).map { _ in pieces.randomElement(using: &random)! }.joined()
            let size = 4 * Int.random(in: 24...80, using: &random), reach = 4 * Int.random(in: 2...20, using: &random)
            XCTAssertEqual(parts(Data(text.utf8), size: size, reach: reach).joined(), text)
            for (mark, encoding) in [([0xFF, 0xFE], String.Encoding.utf16LittleEndian), ([0xFE, 0xFF], .utf16BigEndian), ([0xFF, 0xFE, 0, 0], .utf32LittleEndian), ([0, 0, 0xFE, 0xFF], .utf32BigEndian)] as [([UInt8], String.Encoding)] {
                XCTAssertEqual(parts(Data(mark) + text.data(using: encoding)!, size: size, reach: reach).joined(), text, "\(encoding)")
            }
        }
    }
    func testPartsBeginWithALineAndOddBytesDoNoHarm() {
        let lines = (0..<4_000).map { "line \($0)\n" }.joined(), all = parts(Data(lines.utf8), size: 1_024, reach: 64)
        XCTAssertGreaterThan(all.count, 20)
        XCTAssertTrue(all.allSatisfy { $0.hasPrefix("line ") && $0.hasSuffix("\n") && !$0.isEmpty })
        // Latin letters of an older Windows, a single broken letter among good ones, and noise.
        XCTAssertEqual(parts(Data([0x63, 0x61, 0x66, 0xE9]), size: 1_024, reach: 64), ["café"])
        XCTAssertEqual(parts(Data("éé".utf8) + Data([0xFF]), size: 1_024, reach: 64), ["éé\u{FFFD}"])
        var random = Numbers(state: 3)
        for _ in 0..<300 {
            let noise = Data((0..<Int.random(in: 0...3_000, using: &random)).map { _ in UInt8.random(in: 0...255, using: &random) })
            _ = parts(noise, size: 256, reach: 32)
        }
        XCTAssertEqual(TextPages(bytes: 0, head: Data()).count, 1); XCTAssertEqual(parts(Data(), size: 256, reach: 32), [""])
        XCTAssertEqual(TextPages(bytes: 120_000_000, head: Data("a".utf8)).count, 229)
    }
}
