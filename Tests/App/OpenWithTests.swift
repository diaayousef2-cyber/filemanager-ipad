import PDFKit
import SwiftUI
import XCTest
@testable import FileManager
import FileManagerCore

/// Files shown as something else than their names say, and the places bars leave free.
@MainActor final class OpenWithTests: XCTestCase {
    private var root: URL!
    override func setUp() async throws { root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    override func tearDown() async throws { PrivacyShield.shared.hide(); try? FileManager.default.removeItem(at: root) }

    private func pdf() -> Data {
        UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 200, height: 300)).pdfData { $0.beginPage(); UIColor.red.setFill(); UIRectFill(CGRect(x: 20, y: 20, width: 50, height: 50)) }
    }
    private func model(_ files: [String: Data]) async throws -> AppModel {
        let model = AppModel.testing(root); await model.start()
        for (name, data) in files { try data.write(to: model.publicStore.fileURL("Documents").appendingPathComponent(name)) }
        model.openStandardFolder("Documents"); try await model.settled()
        return model
    }
    private func row(_ name: String, _ model: AppModel) throws -> ExplorerEntry { try XCTUnwrap(model.visible.first { $0.name == name }) }
    private func opened(_ model: AppModel, _ kind: FileKind) async throws -> OpenFile {
        for _ in 0..<200 { if let file = model.opened, file.kind == kind { return file }; try await Task.sleep(for: .milliseconds(20)) }
        XCTFail("not shown as \(kind)"); throw CancellationError()
    }

    func testWhatPlainlyCannotBeShownSaysSo() {
        func refusal(_ bytes: Data, _ kind: FileKind, readable: Bool = true) -> String? { FileLook(bytes).refusal(kind, readable: readable) }
        let text = Data("#EXTM3U\nhttp://example.com/a.ts\n".utf8), wide = Data([0xFF, 0xFE]) + "wide".data(using: .utf16LittleEndian)!
        let film = Data([0, 0, 0, 24]) + Data("ftypisom".utf8) + Data(count: 64), noise = Data((0..<200).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 128) })
        for kind in [FileKind.video, .audio, .image, .archive, .pdf] {
            XCTAssertNotNil(refusal(text, kind), "\(kind): a list of addresses never reaches a decoder")
            XCTAssertNotNil(refusal(wide, kind)); XCTAssertNotNil(refusal(Data(), kind))
        }
        XCTAssertNil(refusal(text, .text)); XCTAssertNil(refusal(wide, .text)); XCTAssertNil(refusal(Data(), .text)); XCTAssertNil(refusal(text, .html))
        XCTAssertNil(refusal(film, .video)); XCTAssertNil(refusal(film, .audio)); XCTAssertNotNil(refusal(film, .text)); XCTAssertNotNil(refusal(film, .pdf))
        XCTAssertNil(refusal(pdf(), .pdf)); XCTAssertNil(refusal(Data(" \n".utf8) + pdf(), .pdf)); XCTAssertNotNil(refusal(pdf(), .text))
        XCTAssertNil(refusal(noise, .video), "what cannot be told is tried")
        XCTAssertNil(refusal(noise, .archive)); XCTAssertNotNil(refusal(noise, .archive, readable: false), "no readable copy of a private file for nothing")
        XCTAssertNil(refusal(Data([0x50, 0x4B, 3, 4]) + Data(count: 40), .archive, readable: false))
    }

    func testAChoiceCountsOnceAndIsKeptOnlyWhenAsked() async throws {
        let bytes = pdf(), model = try await model(["scan.dat": bytes])
        XCTAssertEqual(try row("scan.dat", model).kind, .document)
        model.open(try row("scan.dat", model), with: .pdf)
        let file = try await opened(model, .pdf)
        XCTAssertTrue(file.forced); XCTAssertNil(file.refusal); XCTAssertEqual(file.entry.kind, .document)
        guard case .native(let document) = try await PDFPresentation.open(file) else { return XCTFail("not read") }
        XCTAssertEqual(document.document.pageCount, 1)
        model.closePreview()
        model.openItem(try row("scan.dat", model)); _ = try await opened(model, .document)
        model.keepViewer(.pdf, for: try row("scan.dat", model))
        XCTAssertEqual(model.opened?.entry.openAs, .pdf, "the open file knows at once")
        model.closePreview(); try await model.settled()
        XCTAssertEqual(try row("scan.dat", model).openAs, .pdf)
        model.openItem(try row("scan.dat", model)); _ = try await opened(model, .pdf)
        // Behind the browser and back it is still what it was shown as.
        model.openBrowser(); XCTAssertNil(model.opened); model.leaveBrowser(); _ = try await opened(model, .pdf)
        model.closePreview()
        model.keepViewer(nil, for: try row("scan.dat", model)); try await model.settled()
        XCTAssertNil(try row("scan.dat", model).openAs)
        XCTAssertEqual(try Data(contentsOf: model.publicStore.fileURL("Documents/scan.dat")), bytes)
    }

    func testTextShownAgainstItsNameIsOnlyReadWhereItsEncodingIsGuessed() async throws {
        let latin = Data("Stra\u{DF}e und K\u{F6}ln, ganz sch\u{F6}n weit".unicodeScalars.map { UInt8($0.value) })
        let model = try await model(["plain.dat": Data("hello".utf8), "old.dat": latin])
        for (name, locked) in [("plain.dat", false), ("old.dat", true)] {
            model.open(try row(name, model), with: .text)
            let draft = TextDraft(try await opened(model, .text))
            await draft.load(model)
            XCTAssertNil(draft.failure, name); XCTAssertTrue(draft.loaded, name); XCTAssertEqual(draft.locked, locked, name)
            draft.text += "!"; XCTAssertEqual(draft.savable, !locked, name)
            model.closePreview()
        }
    }

    func testPrivateFilesNeverGoToQuickLookForIt() async throws {
        let model = AppModel.testing(root); await model.start()
        try await model.openTestVault()
        let page = AppModel.entry(try await model.vault.importData(Data("<p>hi</p>".utf8), name: "page.html", parent: nil))
        let letter = AppModel.entry(try await model.vault.importData(pdf(), name: "letter.docx", parent: nil))
        XCTAssertFalse(page.viewers.contains(.document)); XCTAssertTrue(letter.viewers.contains(.document), "its usual viewer, which asks first")
        model.open(page, with: .document)
        try await Task.sleep(for: .milliseconds(300)); XCTAssertNil(model.opened)
        model.open(page, with: .text)
        let source = TextDraft(try await opened(model, .text)); await source.load(model)
        XCTAssertEqual(source.text, "<p>hi</p>"); XCTAssertFalse(source.locked)
        XCTAssertEqual(model.workspace().openedAs, "text", "sealed with the library")
        model.open(letter, with: .pdf)
        guard case .native(let document) = try await PDFPresentation.open(try await opened(model, .pdf)) else { return XCTFail("not read") }
        XCTAssertEqual(document.document.pageCount, 1)
        model.closePreview()
    }

    // MARK: Corners

    func testABarIsBelievedOnlyWhereItHasComeToRest() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene); window.frame = CGRect(x: 0, y: 0, width: 800, height: 600); window.isHidden = false
        defer { window.isHidden = true }
        let page = UIView(frame: window.bounds), bar = UIView(frame: CGRect(x: 0, y: 24, width: 800, height: 54))
        page.addSubview(bar); window.addSubview(page)
        XCTAssertEqual(BarRest.place(of: bar), CGRect(x: 0, y: 24, width: 800, height: 54))
        // Growing out of a tile, as every viewer opens.
        page.transform = CGAffineTransform(scaleX: 0.4, y: 0.4)
        XCTAssertNil(BarRest.place(of: bar))
        let rest = BarRest(), told = expectation(description: "told once it stands")
        var places: [CGRect?] = []
        rest.wait(for: bar) { places.append(BarRest.place(of: bar)); told.fulfill() }
        try await Task.sleep(for: .milliseconds(400)); XCTAssertTrue(places.isEmpty)
        page.transform = .identity
        await fulfillment(of: [told], timeout: 3)
        XCTAssertEqual(places, [CGRect(x: 0, y: 24, width: 800, height: 54)])
    }

    func testOnlyTheCornerThatIsReachedGivesWay() {
        func reached(_ frame: CGRect, rightToLeft: Bool = false) -> Set<HorizontalEdge> { Corners.reached(by: frame, width: 1210, leading: 38, trailing: 38, middle: 54, rightToLeft: rightToLeft) }
        XCTAssertEqual(reached(CGRect(x: 250, y: 60, width: 700, height: 700)), [], "a sheet in the middle")
        XCTAssertEqual(reached(CGRect(x: 0, y: 0, width: 1210, height: 834)), [.leading, .trailing])
        XCTAssertEqual(reached(CGRect(x: 800, y: 40, width: 400, height: 500)), [.trailing])
        XCTAssertEqual(reached(CGRect(x: 800, y: 40, width: 400, height: 500), rightToLeft: true), [.leading])
        XCTAssertEqual(reached(CGRect(x: 800, y: 90, width: 400, height: 500)), [], "a popover under the bar")
        let corners = Corners(), a = UUID(), b = UUID()
        corners.suspend(a, [.trailing]); corners.suspend(b)
        XCTAssertTrue(corners.givesWay(.leading)); corners.resume(b)
        XCTAssertFalse(corners.givesWay(.leading)); XCTAssertTrue(corners.givesWay(.trailing))
        corners.suspend(a, []); XCTAssertTrue(corners.suspensions.isEmpty)
    }
}
