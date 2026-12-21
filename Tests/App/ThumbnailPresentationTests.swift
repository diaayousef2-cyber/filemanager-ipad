import XCTest
import UIKit
import FileManagerCore
@testable import FileManager

@MainActor final class ThumbnailPresentationTests: XCTestCase {
    private func image(_ color: UIColor, width: Int = 32, height: Int = 32) -> UIImage {
        let size = CGSize(width: width, height: height), format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            color.setFill(); ctx.fill(CGRect(origin: .zero, size: size))
        }
    }

    func testChoosingUnchangedDefaultActuallyAttachesCoverWithoutWritingOriginal() {
        var delivered: [ThumbnailChoice?] = [], written: [ThumbnailChoice?] = []
        ThumbnailEdit.commit(nil, previous: nil, owner: { delivered.append($0) }, write: { written.append($0) })
        XCTAssertEqual(delivered.count, 1); XCTAssertNil(delivered[0]); XCTAssertTrue(written.isEmpty)
        let aspect = 16.0 / 9, crop = CropPlacement(zoom: 2.7, offsetX: -0.3, offsetY: 0.27).crop(aspect: aspect)
        let old = ThumbnailChoice.still(at: 2, crop: crop)
        let restored = CropPlacement(crop: crop, aspect: aspect)
        let edit = ThumbnailChoice.still(at: 2, crop: ThumbnailEdit.crop(restored, previous: crop, aspect: aspect))
        ThumbnailEdit.commit(edit, previous: old, owner: { delivered.append($0) }, write: { written.append($0) })
        XCTAssertEqual(delivered.last ?? nil, old, "Keep identical crop bytes and cache revision")
        ThumbnailEdit.commit(edit, previous: old, owner: nil, write: { written.append($0) })
        XCTAssertTrue(written.isEmpty)
        ThumbnailEdit.commit(nil, previous: old, owner: nil, write: { written.append($0) })
        XCTAssertEqual(written.count, 1)
    }

    func testStillOnlyPickerDoesNotPinLoopAndWarmPosterStillUpgradesToLive() throws {
        let poster = image(.red), first = try XCTUnwrap(poster.cgImage)
        let set = FrameSet(frames: [first, first], interval: 1)
        let warming = ThumbnailSeed.resolve(live: true, still: poster, loop: nil, placeholder: nil)
        XCTAssertTrue(warming.image === poster); XCTAssertFalse(warming.complete)
        let live = ThumbnailSeed.resolve(live: true, still: poster, loop: set, placeholder: nil)
        XCTAssertTrue(live.frames === set); XCTAssertTrue(live.complete)
        let frozen = ThumbnailSeed.resolve(live: false, still: nil, loop: set, placeholder: nil)
        XCTAssertTrue(frozen.complete); XCTAssertNotNil(frozen.image); XCTAssertNil(frozen.frames)
        XCTAssertNil(ThumbnailCodec.decode(try XCTUnwrap(poster.pngData()), side: 128))
        XCTAssertNil(ThumbnailCodec.decode(try XCTUnwrap(image(.green, width: 32, height: 16).pngData())))
        XCTAssertEqual(ThumbnailCodec.decode(try XCTUnwrap(poster.pngData()), side: 32)?.width, 32)
    }

    func testTwoFingerEditorRestoresNormalScrollingOutsideInteractiveMode() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 650))
        let scroll = UIScrollView(frame: window.bounds); window.addSubview(scroll)
        let pan = scroll.panGestureRecognizer; pan.maximumNumberOfTouches = 4
        let stage = CropStageView(frame: scroll.bounds); scroll.addSubview(stage)
        stage.configure(player: nil, image: nil, aspect: 1, placement: CropPlacement(), interactive: true)
        let cropPan = try XCTUnwrap(stage.gestureRecognizers?.compactMap { $0 as? UIPanGestureRecognizer }.first)
        XCTAssertEqual(pan.maximumNumberOfTouches, 1)
        XCTAssertEqual(cropPan.minimumNumberOfTouches, 2); XCTAssertEqual(cropPan.maximumNumberOfTouches, 2)
        stage.configure(player: nil, image: nil, aspect: 1, placement: CropPlacement(), interactive: false)
        XCTAssertEqual(pan.maximumNumberOfTouches, 4)
        stage.configure(player: nil, image: nil, aspect: 1, placement: CropPlacement(), interactive: true)
        stage.removeFromSuperview()
        XCTAssertEqual(pan.maximumNumberOfTouches, 4); XCTAssertTrue(pan.isEnabled)
    }

    func testScrollableGraceAndNestedSheetsDoNotFreezeTheTopEditor() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 500, height: 700))
        let controller = UIViewController(); window.rootViewController = controller; window.isHidden = false
        defer { window.isHidden = true }
        let base = controller.view!, lower = UIView(frame: window.bounds), upper = UIView(frame: window.bounds)
        base.addSubview(lower); base.addSubview(upper)
        let scroll = UIScrollView(frame: CGRect(x: 20, y: 40, width: 300, height: 180))
        scroll.contentSize = CGSize(width: 300, height: 900); upper.addSubview(scroll)
        let tile = FlipbookSurface(frame: CGRect(x: 5, y: 210, width: 40, height: 40)); scroll.addSubview(tile)
        XCTAssertTrue(tile.nearViewport, "A tile just beyond the scroll edge is in grace")
        tile.frame.origin.y = 350; XCTAssertFalse(tile.nearViewport)
        scroll.contentOffset.y = 300; XCTAssertTrue(tile.nearViewport)
        XCTAssertFalse(tile.covered(by: [lower, upper], in: window), "Lower siblings cannot cover an editor presented above them")
        let overlay = UIView(frame: window.bounds); base.addSubview(overlay)
        XCTAssertTrue(tile.covered(by: [lower, upper, overlay], in: window))
        overlay.isHidden = true; XCTAssertFalse(tile.covered(by: [lower, upper, overlay], in: window))
        let frame = try XCTUnwrap(image(.blue).cgImage)
        tile.set(FrameSet(frames: [frame, frame], interval: 1))
        _ = tile.advance(at: 10)
        XCTAssertEqual(tile.advance(at: 10.8), 0.2, accuracy: 0.00001)
        tile.presentationVisible = false; XCTAssertFalse(tile.nearViewport)
        tile.presentationVisible = true
        XCTAssertEqual(tile.advance(at: 99), 0.2, accuracy: 0.00001, "Hidden time never advances the flipbook")
    }

    func testCoverIdentitySurvivesMoveButNotReplacementAndPickerLimitsMatchingKindsOnly() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("Public")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = PublicStore(root: root, trash: base.appendingPathComponent("Trash"))
        let branch = root.appendingPathComponent("Match Folder"); try FileManager.default.createDirectory(at: branch, withIntermediateDirectories: true)
        for i in 0..<8 { try Data([1]).write(to: branch.appendingPathComponent("Match \(i).txt")) }
        let url = branch.appendingPathComponent("Match.mp4")
        try Data([2]).write(to: url)
        let name = "Match Folder/Match.mp4"
        let first = try XCTUnwrap(PublicFileIdentity.read(url))
        let original = PlaylistReference(path: name, identity: first)
        let moved = branch.appendingPathComponent("Match Moved.mp4"); try FileManager.default.moveItem(at: url, to: moved)
        try Data([3]).write(to: url)
        let reloaded = try await store.list("Match Folder").map(AppModel.entry)
        XCTAssertTrue(try XCTUnwrap(reloaded.first { $0.name == "Match Moved.mp4" }).matchesFolderArtwork(original))
        XCTAssertFalse(try XCTUnwrap(reloaded.first { $0.name == "Match.mp4" }).matchesFolderArtwork(original))
        let videoOnly = LibraryFilePicker.Mode.visual.searchKinds
        let hits = try await store.search("Match", limit: 1, kinds: videoOnly)
        XCTAssertEqual(hits.map(\.kind), [.video])
        let folders = try await store.search("Match", limit: 1, kinds: LibraryFilePicker.Mode.foldersOnly.searchKinds)
        XCTAssertEqual(folders.map(\.kind), [.folder])
        let vault = VaultStore(root: base.appendingPathComponent("Vault"), keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "2468")
        _ = try await vault.createFolder(name: "Match Folder", parent: nil)
        _ = try await vault.importData(Data([1]), name: "Match.txt", parent: nil)
        _ = try await vault.importData(Data([2]), name: "Match.mp4", parent: nil)
        let privateHits = try await vault.search("Match", limit: 1, kinds: videoOnly)
        XCTAssertEqual(privateHits.map(\.kind), [.video])
    }
}
