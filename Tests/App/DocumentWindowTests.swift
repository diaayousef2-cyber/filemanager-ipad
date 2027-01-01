import PDFKit
import SwiftUI
import XCTest
@testable import FileManager
import FileManagerCore

/// Documents as windows of the stage.
@MainActor final class DocumentWindowTests: XCTestCase {
    private var root: URL!
    override func setUp() async throws { root = Foundation.FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    override func tearDown() async throws { PrivacyShield.shared.hide(); try? Foundation.FileManager.default.removeItem(at: root) }

    /// Two private texts, one docked: both keep what was typed through a lock, in their places, and closing one asks first.
    func testPrivateDocumentsKeepTheirPlacesAndTextThroughALock() async throws {
        let model = AppModel.testing(root)
        await model.start(); try await model.openTestVault()
        try await model.vault.createText(name: "One.txt", text: "one", parent: nil)
        try await model.vault.createText(name: "Two.txt", text: "two", parent: nil)
        let items = try await model.vault.list(parent: nil), stage = model.stage
        let one = AppModel.entry(try XCTUnwrap(items.first { $0.name == "One.txt" })), two = AppModel.entry(try XCTUnwrap(items.first { $0.name == "Two.txt" }))
        model.presentPreview(try await model.open(one)); model.previewWorkspace.note = "one, changed"
        let first = try XCTUnwrap(model.front?.id)
        stage.place(first, at: .leading)
        XCTAssertNil(model.opened, "docked, it no longer covers the app"); XCTAssertEqual(stage.state.window(first)?.mode.dock, .leading)
        model.presentPreview(try await model.open(two)); model.previewWorkspace.note = "two, changed"
        XCTAssertEqual(stage.documents.count, 2); XCTAssertEqual(model.typedFiles.count, 2)
        XCTAssertFalse(stage.leave(first)); XCTAssertEqual(stage.documents[first]?.asked, 1); XCTAssertNotNil(stage.documents[first])
        model.lock()
        XCTAssertTrue(stage.documents.isEmpty); XCTAssertTrue(stage.state.windows.isEmpty); XCTAssertNil(model.opened)
        try await model.unlock("2468")
        XCTAssertEqual(model.opened?.entry.vaultID, two.vaultID); XCTAssertEqual(model.previewWorkspace.note, "two, changed")
        XCTAssertEqual(stage.state.window(first)?.mode.dock, .leading); XCTAssertEqual(stage.documents[first]?.workspace.note, "one, changed")
        let after = try await model.vault.list(parent: nil).map(\.name)
        XCTAssertFalse(after.contains { $0.hasPrefix("Recovered") }, "what is back in its editor is no recovered file as well")
        stage.expand(first); XCTAssertEqual(model.opened?.entry.vaultID, one.vaultID)
        stage.collapse(); XCTAssertEqual(model.opened?.entry.vaultID, two.vaultID)
        stage.closeAll(); XCTAssertNil(model.opened); await model.vault.lock()
    }

    /// On screen: a docked PDF lies in its place between the system's bars, one finger recognizer watches bar and page, and only a page
    /// at its top that is not zoomed gives a swipe away.
    func testPDFStandsInItsPlaceAndKeepsItsOwnSwipes() async throws {
        let model = AppModel.testing(root), stage = model.stage
        await model.start()
        let url = try model.publicStore.fileURL("Documents/pages.pdf")
        try UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 400, height: 560)).pdfData { context in for _ in 0..<8 { context.beginPage() } }.write(to: url)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene), window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: StageHost(stage: stage) { Color.clear }.environmentObject(model)); window.isHidden = false
        defer { stage.closeAll(); window.isHidden = true; window.rootViewController = nil }
        model.presentPreview(try await model.open(ExplorerEntry(id: "Documents/pages.pdf", name: "pages.pdf", kind: .pdf, size: 1, modified: Date(), publicPath: "Documents/pages.pdf")))
        let id = try XCTUnwrap(model.front?.id)
        func pdf(_ view: UIView) -> PDFView? { view as? PDFView ?? view.subviews.lazy.compactMap(pdf).first }
        func until(_ what: String, _ done: () -> Bool) async throws {
            for _ in 0..<200 { if done() { return }; try await Task.sleep(for: .milliseconds(50)) }
            XCTFail(what)
        }
        try await until("the PDF never came") { pdf(window)?.document != nil && pdf(window)!.bounds.width > 100 }
        let page = try XCTUnwrap(pdf(window))
        var responder: UIResponder? = page
        while let next = responder, !(next is UINavigationController) { responder = next.next }
        let navigation = try XCTUnwrap(responder as? UINavigationController)
        XCTAssertEqual(navigation.view.gestureRecognizers?.filter { $0.delegate is DocumentDrag.Coordinator }.count, 1)
        stage.place(id, at: .trailing)
        let space = try XCTUnwrap(stage.space)
        let frame = try XCTUnwrap(stage.layout(stage.state, full: space.full, safe: space.safe).frames[id]).cgRect
        try await until("it is not where the dock is") {
            let shown = navigation.view.convert(navigation.view.bounds, to: window)
            return abs(shown.minX - frame.minX) < 2 && abs(shown.maxX - frame.maxX) < 2 && shown.maxY <= frame.maxY + 1
        }
        XCTAssertTrue(pdf(window) === page, "the same view, with its place in the file")
        let scroll = try XCTUnwrap(page.subviews.compactMap { $0 as? UIScrollView }.first)
        func swipe() -> (scrolled: Double, zoomed: Bool) { DocumentDrag.Coordinator.page(under: scroll.subviews.first ?? scroll, in: navigation.view) }
        page.goToFirstPage(nil); scroll.contentOffset.y = -scroll.adjustedContentInset.top
        XCTAssertLessThanOrEqual(swipe().scrolled, 1); XCTAssertFalse(swipe().zoomed)
        scroll.contentOffset.y = 300; XCTAssertGreaterThan(swipe().scrolled, 100)
        page.scaleFactor = page.scaleFactorForSizeToFit * 2; XCTAssertTrue(swipe().zoomed)
    }
}
