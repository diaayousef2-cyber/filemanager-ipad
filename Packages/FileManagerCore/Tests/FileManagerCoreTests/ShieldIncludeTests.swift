import XCTest
@testable import FileManagerCore

final class ShieldIncludeTests: XCTestCase {
    func testAllowIsNotUnlimitedWebViewsEvenWithShieldsOff() throws {
        let sites = PublicSuffixList(text: "com")
        var limiter = ShieldRateLimiter()
        var request = ShieldPolicy.PopupRequest(now: 11, linkActivated: false, target: nil, openerSite: "example.com", activation: nil,
            listed: false, shieldsUp: false, blockPopups: false, sitePolicy: .allow, openPopups: 0, recentlyBlocked: false)
        for _ in 0..<3 { XCTAssertEqual(ShieldPolicy.decide(request, limiter: &limiter, sites: sites), .allow(background: false)) }
        XCTAssertEqual(ShieldPolicy.decide(request, limiter: &limiter, sites: sites), .block(.flood))
        request.now += 15
        request.openPopups = ShieldPolicy.popupsPerTab
        XCTAssertEqual(ShieldPolicy.decide(request, limiter: &limiter, sites: sites), .block(.perTabLimit))
        request.openPopups = 0
        XCTAssertEqual(ShieldPolicy.decide(request, limiter: &limiter, sites: sites), .allow(background: false))
    }

    func testBadfilterPrepassHasSameBoundsAndConditionsAsApplication() {
        var settings = ShieldFilterCompiler.Options()
        settings.maximumLines = 1
        let block = "||ads.example^"
        func compiled(_ text: String) -> Bool {
            ShieldFilterCompiler.compile([.init(id: "fixture", text: text)], options: settings).hosts.blocked.contains("ads.example")
        }
        XCTAssertTrue(compiled(block + "\n" + block + "$badfilter"))
        settings.maximumLines = 100
        XCTAssertFalse(compiled(block + "\n" + block + "$BaDFiLTER"))
        XCTAssertTrue(compiled(block + "\n!#if env_unknown\n" + block + "$badfilter\n!#endif"))
        XCTAssertFalse(compiled(block + "\n!#if env_unknown\n!#else\n" + block + "$badfilter\n!#endif"))
        settings.maximumLineBytes = block.utf8.count
        XCTAssertTrue(compiled(block + "\n" + block + "$badfilter"))
    }

    func testExceptionAmplificationIsRejectedWithoutAllocatingOversizedChunksOrDroppingExceptions() throws {
        var set = ShieldRuleSet()
        set.blockGroups = [.ads: Array(repeating: "block", count: 40)]
        set.exceptionRules = Array(repeating: "allow", count: 90)
        let repeated = set.exceptionRules.count + ShieldFilterCompiler.baitExceptions.count
        XCTAssertThrowsError(try set.checkedContentRuleChunks(maximumRules: repeated))
        XCTAssertThrowsError(try set.checkedContentRuleChunks(maximumRules: repeated + 1, maximumEmittedRules: 400))
        let good = try set.checkedContentRuleChunks(maximumRules: repeated + 10, maximumEmittedRules: 40 + 4 * repeated)
        XCTAssertEqual(good.count, 4)
        XCTAssertTrue(good.allSatisfy { $0.rules.count == repeated + 10 && $0.rules.filter { $0 == "allow" }.count == 90 })
        XCTAssertThrowsError(try set.checkedContentRuleChunks(maximumRules: Int.min))
    }

    func testExpandedUTF8BytesAreBoundedAndTrailingNewlinesStayExact() throws {
        let top = "!#include a.txt\n!#include a.txt\n"
        let one = "! >>> a.txt\ncafé\n! <<< a.txt\n"
        let expected = one + one
        XCTAssertEqual(try ShieldListIncludes.inline(top, maximumBytes: expected.utf8.count) { _ in "café" }, expected)
        XCTAssertThrowsError(try ShieldListIncludes.inline(top, maximumBytes: expected.utf8.count - 1) { _ in "café" })
        XCTAssertThrowsError(try ShieldListIncludes.inline("plain", maximumBytes: 4) { _ in nil })
        XCTAssertEqual(try ShieldListIncludes.inline("", maximumBytes: 0) { _ in nil }, "")
    }
}
