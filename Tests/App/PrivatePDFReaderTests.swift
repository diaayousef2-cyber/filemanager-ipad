import CoreGraphics
import FileManagerCore
import SwiftUI
import UIKit
import XCTest
@testable import FileManager

@MainActor final class PrivatePDFReaderTests: XCTestCase {
    /// Keep native Apple code exercised on both public and authenticated providers.
    /// The sparse extent is bigger than the old 256 MiB RAM cap but not allocated.
    private func writePDF(_ url: URL, sparse: Bool = false) throws {
        var data = Data("%PDF-1.4\n".utf8), offsets = [0]
        let red = "1 0 0 rg 0 0 200 400 re f\n", blue = "0 0 1 rg 0 0 200 400 re f\n"
        let objects = ["<< /Type /Catalog /Pages 2 0 R >>", "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>",
                       "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 400] /Contents 5 0 R /Resources << >> >>",
                       "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 400] /Rotate 90 /Contents 6 0 R /Resources << >> >>",
                       "<< /Length \(red.utf8.count) >>\nstream\n" + red + "endstream", "<< /Length \(blue.utf8.count) >>\nstream\n" + blue + "endstream"]
        for (i, value) in objects.enumerated() { offsets.append(data.count); data.append(Data("\(i+1) 0 obj\n\(value)\nendobj\n".utf8)) }
        let xref = sparse ? UInt64(300 * 1_048_576) : UInt64(data.count)
        let rows = offsets.dropFirst().map { String(format: "%010d 00000 n \n", $0) }.joined()
        let end = "xref\n0 7\n0000000000 65535 f \n" + rows + "trailer\n<< /Size 7 /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n"
        try data.write(to: url); let f = try FileHandle(forWritingTo: url); defer { try? f.close() }
        try f.seek(toOffset: xref); try f.write(contentsOf: Data(end.utf8))
    }

    private func color(_ image: CGImage) throws -> [UInt8] {
        var rgba = [UInt8](repeating: 0, count: 4)
        try rgba.withUnsafeMutableBytes { buf in
            let ctx = try XCTUnwrap(CGContext(data: buf.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                               space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return rgba
    }

    func testLargeSparsePagesAreRotatedCorrectlyCachedAndReleasedWithoutStaging() async throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true); defer { try? fm.removeItem(at: root) }
        let url = root.appendingPathComponent("Large.pdf"); try writePDF(url, sparse: true)
        let item = ExplorerEntry(id: "pdf", name: "Large.pdf", kind: .pdf, size: 300 * 1_048_576 + 200, modified: .now, publicPath: "Large.pdf")
        let viewer = try await SeekablePrivatePDF.open(OpenFile(entry: item, url: url)); XCTAssertEqual(viewer.pageCount, 2)
        let red = try await viewer.image(page: 1, pixels: 200), blue = try await viewer.image(page: 2, pixels: 650)
        XCTAssertEqual([red.width, red.height], [384, 768]); XCTAssertEqual([blue.width, blue.height], [768, 384])
        let r = try color(red), b = try color(blue); XCTAssertGreaterThan(r[0], 230); XCTAssertLessThan(r[2], 25); XCTAssertGreaterThan(b[2], 230); XCTAssertLessThan(b[0], 25)
        let hit = try await viewer.image(page: 1, pixels: 600); XCTAssertTrue(hit === red)
        for number in [1, 2, 1] { _ = try await viewer.image(page: number, pixels: .greatestFiniteMagnitude) }
        let cost = await viewer.cachedBytes; XCTAssertGreaterThan(cost, 0); XCTAssertLessThanOrEqual(cost, SeekablePrivatePDF.cacheLimit)
        do { _ = try await viewer.image(page: 3, pixels: 768); XCTFail("Nonexistent page rendered") } catch { XCTAssertEqual(error as? FMError, .invalidData) }
        let cancelled = Task { () throws -> CGImage in withUnsafeCurrentTask { $0?.cancel() }; return try await viewer.image(page: 1, pixels: 200) }
        do { _ = try await cancelled.value; XCTFail("Cancelled render published a page") } catch { XCTAssertTrue(error is CancellationError) }
        await viewer.dropCachedPages(); let empty = await viewer.cachedBytes; XCTAssertEqual(empty, 0)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path), ["Large.pdf"])
    }

    func testSmallPicturesOfAllPages() async throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true); defer { try? fm.removeItem(at: root) }
        let url = root.appendingPathComponent("Pages.pdf"); try writePDF(url)
        let vault = VaultStore(root: root.appendingPathComponent("Vault"), keys: MemoryDeviceKeyStore()); try await vault.setup(passcode: "2468")
        let member = try await vault.importFile(url, parent: nil), reader = try await vault.reader(for: member.id)
        let open = ExplorerEntry(id: "pdf", name: "Pages.pdf", kind: .pdf, size: 1, modified: .now, publicPath: "Pages.pdf")
        // Public and private are drawn alike, turned pages too.
        for file in [OpenFile(entry: open, url: url), OpenFile(entry: AppModel.entry(member), reader: reader)] {
            let pictures = PDFPagePictures(file)
            XCTAssertNil(pictures.known(1))
            let first = try await pictures.picture(1), second = try await pictures.picture(2)
            let red = try XCTUnwrap(first.cgImage), blue = try XCTUnwrap(second.cgImage)
            XCTAssertEqual([red.width, red.height], [210, 420]); XCTAssertEqual([blue.width, blue.height], [420, 210])
            XCTAssertGreaterThan(try color(red)[0], 230); XCTAssertGreaterThan(try color(blue)[2], 230)
            XCTAssertNotNil(pictures.known(1))
            do { _ = try await pictures.picture(3); XCTFail("a page that is not there") } catch {}
        }
        await vault.release(reader); await vault.lock()
    }
    func testSmallAuthenticatedPDFRetainsPDFKitAndRangeRenderingWorksWithoutCleartextFiles() async throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true); defer { try? fm.removeItem(at: root) }
        let url = root.appendingPathComponent("Small.pdf"); try writePDF(url)
        let vault = VaultStore(root: root.appendingPathComponent("Vault"), keys: MemoryDeviceKeyStore()); try await vault.setup(passcode: "2468")
        let member = try await vault.importFile(url, parent: nil); try fm.removeItem(at: url)
        let reader = try await vault.reader(for: member.id), file = OpenFile(entry: AppModel.entry(member), reader: reader)
        guard case .native(let native) = try await PDFPresentation.open(file) else { return XCTFail("Small private PDF must retain PDFKit features") }
        XCTAssertEqual(native.document.pageCount, 2); XCTAssertNil(native.document.documentURL)
        let seekable = try await SeekablePrivatePDF.open(file), page = try await seekable.image(page: 2, pixels: 300)
        let painted = try color(page); XCTAssertGreaterThan(painted[2], 230)
        let pictures = PDFPagePictures(file)
        _ = try await pictures.picture(1); _ = try await pictures.picture(2)
        XCTAssertNotNil(pictures.known(1))
        await vault.release(reader)
        XCTAssertNil(pictures.known(1), "The page chooser retained a decrypted preview after reader revocation")
        do { _ = try await pictures.picture(2); XCTFail("Page chooser served a revoked private preview") }
        catch { XCTAssertEqual(error as? FMError, .locked) }
        do { _ = try await seekable.image(page: 2, pixels: 300); XCTFail("Revoked reader served a private page from RAM") }
        catch { XCTAssertEqual(error as? FMError, .locked) }
        let afterLock = await seekable.cachedBytes; XCTAssertEqual(afterLock, 0)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path), ["Vault"])
    }

}
