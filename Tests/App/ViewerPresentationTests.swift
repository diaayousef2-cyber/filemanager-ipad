import XCTest
import UIKit
import FileManagerCore
@testable import FileManager

@MainActor final class ViewerPresentationTests: XCTestCase {
    func testFolderCoverFromMediaPersistsOnlyReferenceAndIndependentCrop() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = model.publicStore
        let folderName = "Cover destination"
        try await store.createFolder(folderName, in: "")
        let path = "Documents/Source.mp4", bytes = Data([2, 9, 6])
        try bytes.write(to: store.fileURL(path))
        let files = try await store.list("Documents"), destinations = try await store.list("")
        let source = AppModel.entry(try XCTUnwrap(files.first { $0.path == path }))
        let folder = AppModel.entry(try XCTUnwrap(destinations.first { $0.path == folderName }))
        let chosen = ThumbnailChoice.still(at: 1.2, crop: .centered(aspect: 1.7))
        let cover = try XCTUnwrap(FolderThumbnailEditor.cover(for: folder, from: source, thumbnail: chosen))
        XCTAssertEqual(cover.source.path, path); XCTAssertEqual(cover.source.identity, source.publicIdentity)
        XCTAssertEqual(cover.thumbnail, chosen)
        model.updateAnnotation(folder, patch: .folderArtwork(cover))
        try await model.settled()
        let stored = try await store.list("").first { $0.path == folderName }
        XCTAssertEqual(stored?.annotation?.folderArtwork, cover)
        XCTAssertEqual(try Data(contentsOf: store.fileURL(path)), bytes)
        XCTAssertNil(PublicStore.thumbnail(at: try store.fileURL(path)))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: store.fileURL(folderName).path).isEmpty)
        // A private source cannot be assigned to a public folder, even by a stale picker.
        var privateSource = source
        privateSource.publicPath = nil; privateSource.vaultID = UUID()
        XCTAssertNil(FolderThumbnailEditor.cover(for: folder, from: privateSource, thumbnail: chosen))
        XCTAssertNil(FolderThumbnailEditor.cover(for: source, from: source, thumbnail: nil))
    }

    func testMarqueeOneRenderSeamAndIdleStates() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 100))
        let view = DescriptionMarqueeView(frame: CGRect(x: 0, y: 0, width: 120, height: 32))
        window.addSubview(view)
        let track = try XCTUnwrap(view.layer as? CAReplicatorLayer)
        let label = try XCTUnwrap(view.subviews.first as? UILabel)
        let long = String(repeating: "Long description with a space. ", count: 8)
        view.configure(text: long, allowsMotion: true); view.layoutIfNeeded()
        XCTAssertEqual(track.instanceCount, 2)
        let advance = track.instanceTransform.m41
        XCTAssertGreaterThan(abs(advance) - view.textWidth, 20)
        let animation = try XCTUnwrap(label.layer.animation(forKey: "reading") as? CABasicAnimation)
        let shift = try XCTUnwrap(animation.toValue as? NSNumber).doubleValue
        XCTAssertEqual(shift + Double(advance), 0, accuracy: 0.001, "Replica exactly meets the next turn")
        XCTAssertEqual(view.accessibilityLabel, long)
        view.configure(text: long, allowsMotion: false); view.layoutIfNeeded()
        XCTAssertEqual(track.instanceCount, 1); XCTAssertNil(label.layer.animationKeys()?.first)
        view.configure(text: "Fits", allowsMotion: true); view.layoutIfNeeded()
        XCTAssertEqual(track.instanceCount, 1); XCTAssertNil(label.layer.animationKeys()?.first)
        view.configure(text: long, allowsMotion: true); view.layoutIfNeeded(); view.removeFromSuperview()
        XCTAssertEqual(track.instanceCount, 1); XCTAssertNil(label.layer.animationKeys()?.first)
    }
}
