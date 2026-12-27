import XCTest
@testable import FileManagerCore

final class PageVideosTests: XCTestCase {
    /// A page that goes from video to video for hours: what is saved of the capture has to be readable again.
    func testACaptureOfAPageWithEndlessVideosCanBeReadAgain() throws {
        var state = CaptureState()
        let meant = state.group(duration: 5_000, live: false)
        _ = try state.slot(group: meant, sound: false)
        for number in 1...900 { _ = state.group(duration: Double(number) * 4, live: false) }
        XCTAssertEqual(state.group(duration: 5_000.4, live: false), meant)
        let read = try JSONDecoder().decode(CaptureState.self, from: JSONEncoder().encode(state))
        XCTAssertLessThanOrEqual(read.groups.count, 256); XCTAssertEqual(read.slots.count, 1)
        XCTAssertEqual(read.groups[read.slots[0].group].duration, 5_000)
    }

    private func item(_ raw: String, _ height: Int? = nil, group: String? = nil, page: String? = nil) -> PageMediaItem {
        PageMediaItem(url: URL(string: raw)!, kind: .video, height: height, group: group, page: page.flatMap { URL(string: $0) })
    }

    func testExactURLBeatsEarlierWrongAssetAndOnlyAnUnambiguousRenewalMatches() {
        let old = item("https://cdn.example/get?id=A&token=old")
        let wrong = item("https://cdn.example/get?id=B&token=new")
        let fresh = item("https://cdn.example/get?token=new&id=A")
        let other = item("https://cdn.example/get?id=A&token=another")
        var page = PageFindings()
        page.media = [wrong, fresh, old]
        XCTAssertEqual(page.match(old.url, stream: false)?.url, old.url)
        page.media = [wrong, fresh]
        XCTAssertEqual(page.match(old.url, stream: false, hasSavedBytes: true)?.url, fresh.url)
        page.media = [wrong, fresh, other]
        XCTAssertNil(page.match(old.url, stream: false, hasSavedBytes: true), "Two competing fresh links are not a unique match")
        page.media = [wrong]
        XCTAssertNil(page.match(old.url, stream: false), "Even the sole candidate explicitly points to a different object")
    }

    func testExactPathMirrorRemainsPossibleButPartialDoesNotGuessAcrossNamesOrEscapedPathBoundaries() {
        let old = item("https://origin.example/v%2Fclip.mp4?id=A&token=old")
        let one = item("https://a.example/v%2Fclip.mp4?id=A&token=fresh"), two = item("https://b.example/v%2Fclip.mp4?id=A&token=fresh")
        var page = PageFindings(); page.media = [one]
        XCTAssertEqual(page.match(old.url, stream: false, hasSavedBytes: true)?.url, one.url)
        page.media.append(two)
        XCTAssertNil(page.match(old.url, stream: false), "Same path on two mirrors is ambiguous")
        let unescaped = item("https://origin.example/v/clip.mp4?id=A&token=fresh")
        XCTAssertFalse(DownloadPolicy.sameUnsigned(old.url, unescaped.url))
        page.media = [unescaped]
        XCTAssertNil(page.match(old.url, stream: false, hasSavedBytes: true))
        let unrelated = item("https://origin.example/other/unrelated.mp4?id=A")
        page.media = [unrelated]
        XCTAssertNil(page.match(old.url, stream: false, hasSavedBytes: true))
    }

    func testInferredQualityLaddersKeepFullOriginAndStableAssetQuery() {
        let a = item("https://a.video.example/v_360p.mp4?id=A")
        let b = item("https://a.video.example/v_720p.mp4?id=A")
        let others = [
            item("https://b.video.example/v_1080p.mp4?id=A"),
            item("https://a.video.example:8443/v_1080p.mp4?id=A"),
            item("http://a.video.example/v_144p.mp4?id=A"),
            item("https://a.video.example/v_480p.mp4?id=B")
        ]
        let sets = PageVideoFiles.grouped([a,b] + others)
        XCTAssertEqual(sets.count, 5)
        XCTAssertEqual(sets.first?.files.map(\.url), [b.url,a.url])
        XCTAssertTrue(sets.dropFirst().allSatisfy { $0.files.count == 1 })
    }

    func testSeparatePlayersCannotBeRegroupedByFilenameButExplicitCrossCDNSourcesStayTogether() {
        let a = item("https://a.example/v_360p.mp4", 360, group: "e1", page: "https://player.example/first")
        let b = item("https://a.example/v_720p.mp4", 720, group: "e2", page: "https://player.example/first")
        let c = item("https://b.example/quality?id=5", 1080, group: "e1", page: "https://player.example/first")
        let d = item("https://a.example/v_240p.mp4", 240, group: "e1", page: "https://player.example/second")
        XCTAssertEqual(PageVideoFiles.grouped([a,b,d]).map { $0.files.count }, [1,1,1])
        let sets = PageVideoFiles.grouped([a,b,c,d])
        XCTAssertEqual(sets.first?.files.map(\.url), [c.url,a.url])
        XCTAssertEqual(sets.dropFirst().map { $0.files.count }, [1,1])
    }
}
