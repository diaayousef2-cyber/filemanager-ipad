import SwiftUI
import XCTest
@testable import FileManager
import FileManagerCore

@MainActor final class DesignPieceTests: XCTestCase {
    func testInvisiblePlayerCornersOnlyTakeTouchesForThePrivateLock() {
        for leading in [false, true] {
            for wanted in [false, true] {
                for hidden in [false, true] {
                    for suspended in [false, true] {
                        for dragging in [false, true] {
                            for standing in [false, true] {
                                let expected = wanted && standing && !dragging && !suspended && (!hidden || !leading)
                                XCTAssertEqual(CornerWindows.takesTouch(leading: leading, wanted: wanted, concealed: hidden,
                                    suspended: suspended, dragging: dragging, standing: standing), expected)
                            }
                        }
                    }
                }
            }
        }
    }

    func testProgressCommunicatesCompletionPausesAndFailuresWithoutPretendingToRun() {
        XCTAssertEqual(ProgressTone.done.fraction(nil), 1)
        XCTAssertNil(ProgressTone.running.fraction(.nan))
        XCTAssertNil(ProgressTone.paused.fraction(.infinity))
        XCTAssertEqual(ProgressTone.running.fraction(-1), 0)
        XCTAssertEqual(ProgressTone.running.fraction(2), 1)
        XCTAssertEqual(ProgressTone.paused.spoken(nil), "Paused")
        XCTAssertEqual(ProgressTone.failed.spoken(nil), "Failed")
        XCTAssertEqual(ProgressTone.done.spoken(0.1), "Done")
        XCTAssertTrue(ProgressTone.paused.spoken(0.4).hasPrefix("Paused, "))
    }

    func testTypedSettingsConsumeTheWholeNumberRatherThanDroppingArbitraryText() {
        XCTAssertEqual(SliderNumberInput.parse("  \u{2212}\u{0664}\u{066b}\u{0662}  ", whole: false), -4.2)
        XCTAssertEqual(SliderNumberInput.parse("+25,0", whole: true), 25)
        XCTAssertEqual(SliderNumberInput.parse(".75", whole: false), 0.75)
        for input in ["4oops2", "1e9", "1.2.3", "4 2", "7-", "100%", "", "--4", "1,234.5", "NaN"] {
            XCTAssertNil(SliderNumberInput.parse(input, whole: false), input)
        }
        XCTAssertNil(SliderNumberInput.parse("1.6", whole: true))
        XCTAssertNil(SliderNumberInput.parse(String(repeating: "9", count: 2_000), whole: false))
    }

    func testWideLabelsWrapInsideTheProposedWidthInsteadOfEscapingTheCard() {
        let host = UIHostingController(rootView: FlowLayout {
            Text("An unusually long and descriptive status for a media file in a narrow window")
                .font(.system(size: 22)).fixedSize(horizontal: false, vertical: true)
        })
        let narrow = host.sizeThatFits(in: CGSize(width: 160, height: 2_000))
        let wide = host.sizeThatFits(in: CGSize(width: 900, height: 2_000))
        XCTAssertLessThanOrEqual(narrow.width, 161)
        XCTAssertGreaterThan(narrow.height, wide.height * 1.5)
    }

    func testTiedLargestFilesAreStableAcrossEnumerationOrdersAndTotalsCannotTrap() {
        let files = (0..<800).map { index in
            ExplorerEntry(id: String(format: "%04d", index), name: "Sample", kind: .image, size: 42, modified: .distantPast)
        }
        let wanted = Array(files.prefix(StorageSummary.largestLimit).map(\.id))
        XCTAssertEqual(StorageSummary(files.reversed()).largest.map(\.id), wanted)
        XCTAssertEqual(StorageSummary(files).largest.map(\.id), wanted)
        let bogus = [FileKind.image, .image, .audio].enumerated().map { n, k in
            ExplorerEntry(id: "\(n)", name: "Fixture", kind: k, size: .max, modified: .distantPast)
        }
        XCTAssertEqual(StorageSummary(bogus).bytes, .max)
        XCTAssertEqual(StorageSummary(bogus).shares.first?.bytes, .max)
        XCTAssertEqual(StorageBytes.plus(9, -100), 9)
    }

    func testStorageSummaryChecksCancellationEvenForFoldersAndAtTheStart() {
        struct Stopped: Error {}
        let folder = ExplorerEntry(id: "folder", name: "Fixture", kind: .folder, size: 0, modified: .distantPast)
        XCTAssertThrowsError(try StorageSummary(repeatElement(folder, count: 80_000)) { throw Stopped() })
    }
}
