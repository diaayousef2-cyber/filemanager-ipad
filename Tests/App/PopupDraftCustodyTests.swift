import Foundation
import XCTest
import FileManagerCore
@testable import FileManager

@MainActor final class PopupDraftCustodyTests: XCTestCase {
    func testDraftUsesRecordedOpenerAndInitialAddressRatherThanLandingPage() throws {
        let origin = try XCTUnwrap(URL(string: "https://source.invalid/folder/start"))
        let initial = try XCTUnwrap(URL(string: "https://first.invalid/request?label=1"))
        let landing = try XCTUnwrap(URL(string: "https://other.invalid/final"))
        let blocked = ShieldBlockedPopup(url: initial, source: origin, reason: .sitePolicy)
        let a = PopupManager.draftAddresses(opened: nil, blocked: [blocked], current: landing)
        XCTAssertEqual(a.source, origin); XCTAssertEqual(a.target, initial)
        let b = PopupManager.draftAddresses(opened: (origin, initial), blocked: [], current: landing)
        XCTAssertEqual(b.source, origin); XCTAssertEqual(b.target, initial)
    }

    func testMissingOpenerIsNotInventedAndBlankRequestsDoNotMaskUsableOnes() throws {
        let real = try XCTUnwrap(URL(string: "https://first.invalid/request"))
        let other = try XCTUnwrap(URL(string: "https://irrelevant.invalid/"))
        let blank = ShieldBlockedPopup(url: URL(string: "about:blank"), source: other, reason: .notTapped)
        let second = ShieldBlockedPopup(url: real, source: nil, reason: .sitePolicy)
        let draft = PopupManager.draftAddresses(opened: nil, blocked: [blank, second], current: other)
        XCTAssertNil(draft.source); XCTAssertEqual(draft.target, real)
        let empty = PopupManager.draftAddresses(opened: nil, blocked: [blank], current: other)
        XCTAssertEqual(empty.source, other); XCTAssertNil(empty.target)
    }
}
