import Foundation
import PDFKit
import UIKit
import XCTest
import FileManagerCore
@testable import FileManager

/// Media fixtures are created at test time. No downloaded documents, assets or user data.
@MainActor final class ComprehensiveExplorerDocumentTests: XCTestCase {
    private var root: URL!
    private var model: AppModel!
    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("PublicDocumentCases-" + UUID().uuidString)
        model = AppModel.testing(root); await model.start()
    }
    override func tearDown() async throws {
        model.closePreview(); await model.playlistSave?.value
        model = nil; try? FileManager.default.removeItem(at: root)
    }

    private func document(_ bytes: Data, _ name: String) async throws -> OpenFile {
        let path = try await model.publicStore.save(bytes, named: name, in: "Documents")
        let entries = try await model.publicStore.list("Documents")
        let entry = try XCTUnwrap(entries.first { $0.path == path })
        return try await model.open(AppModel.entry(entry))
    }

    func testPDFKeepsSearchableTextOnTheCorrectPagesAndReopensUnchanged() async throws {
        let terms = ["SUNRISE", "NOON", "EVENING"]
        let size = CGRect(x: 0, y: 0, width: 360, height: 520)
        let data = UIGraphicsPDFRenderer(bounds: size).pdfData { renderer in
            for word in terms {
                renderer.beginPage()
                (word as NSString).draw(at: CGPoint(x: 32,y: 42), withAttributes: [.font: UIFont.systemFont(ofSize: 26)])
            }
        }
        let file = try await document(data, "Schedule.pdf")
        for _ in 0..<2 {
            guard case let .native(opened) = try await PDFPresentation.open(file) else { return XCTFail("Public PDF must retain native selection and search") }
            let doc = opened.document
            XCTAssertEqual(doc.pageCount, terms.count)
            for (index, word) in terms.enumerated() {
                XCTAssertTrue(try XCTUnwrap(doc.page(at: index)?.string).contains(word))
                let hits = doc.findString(word, withOptions: []); XCTAssertEqual(hits.count, 1)
                let page = try XCTUnwrap(hits.first?.pages.first); XCTAssertEqual(doc.index(for: page), index)
            }
            XCTAssertTrue(doc.findString("NEVERINFILE",withOptions: []).isEmpty)
            let thumbnail = try XCTUnwrap(DocumentRendering.firstPage(file, side: 96)); XCTAssertEqual(thumbnail.width,96); XCTAssertEqual(thumbnail.height,96)
        }
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(file.url)), data)
    }

    func testUTF16DraftDoesNotRewriteAFileOnReadAndSavesUTF8OnlyAfterEditing() async throws {
        let initial = "ملاحظات\r\nCafe\u{301} 12\n🌙", edited = initial + "\nnext"
        let original = Data([0xff,0xfe]) + (try XCTUnwrap(initial.data(using: .utf16LittleEndian)))
        let f = try await document(original, "Notes.txt"); model.presentPreview(f)
        let d = TextDraft(f); await d.load(model)
        XCTAssertTrue(d.loaded); XCTAssertFalse(d.unsaved); XCTAssertFalse(d.savable)
        XCTAssertEqual(Data(d.text.utf8), Data(initial.utf8)); XCTAssertNotNil(d.encoding)
        let url = try XCTUnwrap(f.url); XCTAssertEqual(try Data(contentsOf: url), original)
        d.text = edited; XCTAssertTrue(d.savable); d.save(model); try await model.settled()
        XCTAssertNil(d.encoding); XCTAssertFalse(d.unsaved); XCTAssertEqual(try Data(contentsOf: url), Data(edited.utf8))
        model.closePreview()
        let entries = try await model.publicStore.list("Documents")
        let newFile = try await model.open(AppModel.entry(try XCTUnwrap(entries.first { $0.name == "Notes.txt" })))
        model.presentPreview(newFile)
        let again = TextDraft(newFile); await again.load(model)
        XCTAssertTrue(again.loaded); XCTAssertEqual(Data(again.text.utf8), Data(edited.utf8)); XCTAssertNil(again.encoding)
    }

    func testReadOnlyLargeLogPageBackForwardAndEndKeepExactTextWithoutRewriting() async throws {
        let line = "Part 001 / ملاحظة / Cafe\u{301} / 🟢\r\n"
        let n = TextDraft.limit / line.utf8.count + 10
        let source = "BEGIN\n" + String(repeating: line, count: n) + "END\n"; let bytes = Data(source.utf8)
        XCTAssertGreaterThan(bytes.count, TextDraft.limit)
        let f = try await document(bytes, "Journal.log"), reader = try FileBytes(f)
        model.presentPreview(f); let draft = TextDraft(f); await draft.load(model)
        XCTAssertFalse(draft.loaded); XCTAssertNotNil(draft.failure); XCTAssertFalse(draft.savable)
        let pages = TextPages(bytes: reader.size,head: try reader.read(0,4096)); XCTAssertGreaterThan(pages.count, 3)
        func page(_ which: Int) throws -> String {
            let window = pages.window(which), data = try reader.read(window.offset,window.count)
            XCTAssertEqual(data.count,window.count); return pages.text(which,data)
        }
        let first = try page(1), middle = try page(pages.count / 2), last = try page(pages.count)
        XCTAssertTrue(first.hasPrefix("BEGIN\n")); XCTAssertFalse(middle.isEmpty); XCTAssertTrue(last.hasSuffix("END\n"))
        XCTAssertEqual(try page(1),first); XCTAssertEqual(try page(pages.count / 2),middle); XCTAssertEqual(try page(pages.count),last)
        let joined = try (1...pages.count).map { try page($0) }.joined()
        XCTAssertTrue(joined.utf8.elementsEqual(bytes), "Page seams lost, duplicated, or reordered document bytes")
        XCTAssertTrue(try Data(contentsOf: XCTUnwrap(f.url)) == bytes, "Reading may not modify the original log")
    }

    func testVisualWordAndSpreadsheetPreviewsRecoverFromUnusableEmbeddedThumbnails() async throws {
        let word = Data("<document><body><p><r><t>Afternoon timetable</t></r></p><p><r><t>Lunch at one</t></r></p></body></document>".utf8)
        let sheet = Data("<worksheet><sheetData><row><c t=\"s\"><v>0</v></c><c><v>42</v></c></row></sheetData></worksheet>".utf8)
        let shared = Data("<sst><si><t>Passengers</t></si></sst>".utf8)
        let invalidPic = Data([1,2,3])
        for (name, entries) in [("Timetable.docx", [("word/document.xml",word),("docProps/thumbnail.jpeg",invalidPic)]),
                                ("Passengers.xlsx", [("xl/worksheets/sheet1.xml",sheet),("xl/sharedStrings.xml",shared)])] {
            let bytes = storedZip(entries)
            let f = try await document(bytes,name)
            let picture = try XCTUnwrap(OfficePicture.firstPage(f, side: 160), name)
            XCTAssertEqual(picture.height,160); XCTAssertEqual(picture.width,160)
            var pixels = [UInt8](repeating:255,count:160*160)
            pixels.withUnsafeMutableBytes { buf in
                guard let ctx = CGContext(data:buf.baseAddress,width:160,height:160,bitsPerComponent:8,bytesPerRow:160,space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGImageAlphaInfo.none.rawValue) else {
                    return XCTFail("No grayscale bitmap for thumbnail verification")
                }
                ctx.draw(picture,in:CGRect(x:0,y:0,width:160,height:160))
            }
            XCTAssertGreaterThan(pixels.lazy.filter { $0 < 164 }.count,20,"A blank square is not a useful Office preview")
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(f.url)),bytes)
        }
        let empty = try await document(storedZip([("word/document.xml",Data("<document><body/></document>".utf8))]),"Blank.docx")
        XCTAssertNil(try OfficePicture.firstPage(empty,side:160),"A document with no illustration or text must not invent a picture")
    }

    func testArchiveSearchReportsNestedPathsAndBytesAndNeverWritesTheSources() async throws {
        let left = Data("planning".utf8), right = Data("final".utf8)
        let files = [("Trip/April/Itinerary.txt",left),("Trip/May/Itinerary.txt",right),("Trip/May/Tickets.txt",Data()),("__MACOSX/._Itinerary.txt",Data([7]))]
        let zip = storedZip(files), f = try await document(zip, "Trip.zip")
        let c = try ArchiveView.Contents(f); XCTAssertEqual(c.files,3); XCTAssertEqual(c.bytes,Int64(left.count + right.count)); XCTAssertNil(c.damage)
        let members = try XCTUnwrap(c.members)
        func paths(_ q: String) throws -> [String] { try ArchiveView.Contents.matches(members,q).map { members[$0].path } }
        XCTAssertEqual(try paths("ITINERARY"),["Trip/April/Itinerary.txt","Trip/May/Itinerary.txt"])
        XCTAssertEqual(try paths("May/"),["Trip/May/Itinerary.txt","Trip/May/Tickets.txt"])
        XCTAssertTrue(try paths("November").isEmpty)
        let out = root.appendingPathComponent("unpacked")
        let result = try ArchiveEngine.extract(url: XCTUnwrap(f.url),destination:out); XCTAssertTrue(result.whole)
        XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent(files[0].0)),left)
        XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent(files[1].0)),right)
        XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent(files[2].0)),Data())
        XCTAssertFalse(FileManager.default.fileExists(atPath:out.appendingPathComponent("__MACOSX").path))
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(f.url)),zip)
    }

    /// Standard method-0 ZIP of short, explicitly named UTF-8 fixture members. No external files,
    /// ZIP utilities, dependencies, online fixtures or opaque downloaded payloads.
    private func storedZip(_ items: [(String,Data)]) -> Data {
        var body = Data(), index = Data()
        func short(_ n: Int, _ d: inout Data) { d.append(UInt8(truncatingIfNeeded:n)); d.append(UInt8(truncatingIfNeeded:n >> 8)) }
        func word(_ n: UInt32, _ d: inout Data) { short(Int(n & 0xffff),&d); short(Int(n >> 16),&d) }
        func checksum(_ bytes: Data) -> UInt32 {
            var v = UInt32.max
            for b in bytes { v ^= UInt32(b); for _ in 0..<8 { v = v >> 1 ^ (v & 1 == 0 ? 0 : 0xedb8_8320) } }
            return ~v
        }
        for (path,data) in items {
            let name = Data(path.utf8), start = UInt32(body.count), size = UInt32(data.count), sum = checksum(data)
            word(0x0403_4b50,&body)
            for v in [20,0x800,0,0,0] { short(v,&body) }
            for v in [sum,size,size] { word(v,&body) }
            short(name.count,&body); short(0,&body); body.append(name); body.append(data)
            word(0x0201_4b50,&index)
            for v in [20,20,0x800,0,0,0] { short(v,&index) }
            for v in [sum,size,size] { word(v,&index) }
            for v in [name.count,0,0,0,0] { short(v,&index) }
            word(0,&index); word(start,&index); index.append(name)
        }
        let start = UInt32(body.count); body.append(index)
        word(0x0605_4b50,&body); short(0,&body); short(0,&body)
        short(items.count,&body); short(items.count,&body); word(UInt32(index.count),&body); word(start,&body); short(0,&body)
        return body
    }
}
