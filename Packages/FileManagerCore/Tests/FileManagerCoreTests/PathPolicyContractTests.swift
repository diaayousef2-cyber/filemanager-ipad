import Foundation
import XCTest
@testable import FileManagerCore

final class PathPolicyContractTests: XCTestCase {
    func testMultilingualNamesAndRelativePathsKeepNativeByteLimits() throws {
        for base in ["Clip", "فيديو", "画像", "café", "cafe\u{301}", "🎞️", "папка"] {
            for index in 0..<256 {
                let name = "\(base)-\(index).mp4", file = "Album/" + name
                XCTAssertNoThrow(try PathPolicy.filename(name))
                XCTAssertNoThrow(try PathPolicy.validate(file))
                XCTAssertThrowsError(try PathPolicy.filename(file))
            }
        }
        let exact = String(repeating: "猫", count: 85)
        XCTAssertEqual(exact.utf8.count, 255)
        XCTAssertNoThrow(try PathPolicy.filename(exact))
        XCTAssertThrowsError(try PathPolicy.filename(exact + "a"))
        let directory = Array(repeating: String(repeating: "a", count: 255), count: 16).joined(separator: "/")
        XCTAssertEqual(directory.utf8.count, 4095)
        XCTAssertNoThrow(try PathPolicy.validate(directory))
        XCTAssertThrowsError(try PathPolicy.validate(directory + "/x"))
        for name in ["", ".", "..", "Clip.", "Clip ", "/Clip", "Clip/", "bad:name"] {
            XCTAssertThrowsError(try PathPolicy.filename(name))
        }
    }

    func testRandomTypedPathsMatchIndependentComponentContract() {
        // Independent byte-level grammar, not another invocation of the C predicate.
        func valid(_ name: String, single: Bool) -> Bool {
            let bytes = Array(name.utf8)
            guard !bytes.isEmpty, bytes.count <= 4096 else { return false }
            let parts = bytes.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
            return (!single || parts.count == 1) && parts.allSatisfy { part in
                !part.isEmpty && part.count <= 255 && part.last != 46 && part.last != 32 &&
                    part.allSatisfy { $0 >= 32 && $0 != 127 && $0 != 92 && $0 != 58 }
            }
        }
        var seed: UInt64 = 0xF11E_2000
        func draw(_ upper: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1
            return Int((seed >> 32) % UInt64(upper))
        }
        let atoms = ["a", "b", "-", "_", "0", "猫", "ملف", "é", "e\u{301}", "✨", ".", " ", "/", ":", "\t"]
        for _ in 0..<6_000 {
            let name = (0..<draw(35)).map { _ in atoms[draw(atoms.count)] }.joined()
            XCTAssertEqual((try? PathPolicy.validate(name)) != nil, valid(name, single: false))
            XCTAssertEqual((try? PathPolicy.filename(name)) != nil, valid(name, single: true))
        }
    }

}
