import SwiftUI
import XCTest
import UIKit
import ImageIO
import UniformTypeIdentifiers
import FileManagerCore
@testable import FileManager

@MainActor final class ThumbnailPresentationTests: XCTestCase {
    func testMPEGMetadataColdReopenDoesNotRewrite() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ThumbnailStore(root: root.appendingPathComponent("Cached"))
        let writer = ThumbnailWriter(store: store, quiet: 0)
        let owner = ThumbnailOwner(space: "public", item: "movie", variant: "v1")
        let slot = ThumbnailSlot(item: owner.item, slot: "mpeg2", variant: owner.variant)
        let vault = VaultStore(root: root.appendingPathComponent("Library"), keys: MemoryDeviceKeyStore())
        let session = try await vault.setupSession(passcode: "2468")
        let sealed = ThumbnailSpace.sealed(try await vault.thumbnailSealer(session: session))
        for space in [ThumbnailSpace.shared, sealed] {
            let disk = MPEGMetadata.Disk(store: store, writer: writer, slot: slot, space: space, owner: owner)
            let first = await MPEGMetadata().lookup("movie", timing: true, disk: disk) { _ in
                try Self.bareVideo(1, timing: true)
            }
            await writer.finish("mpeg|public|movie|v1")
            XCTAssertNotNil(store.read(slot, in: space))
            let cold = MPEGMetadata()
            for timing in [false, true] {
                let hit = await cold.lookup("movie", timing: timing, disk: disk) { _ in
                    XCTFail("Cold cache read reopened the video"); throw CancellationError()
                }
                XCTAssertEqual(hit?.seconds, first?.seconds)
                XCTAssertTrue(writer.names.isEmpty)
            }
            var replacement = slot; replacement.variant = "v2"
            XCTAssertNil(store.read(replacement, in: space))
        }
        await vault.lock()
    }

    func testMPEGMetadataReuseUpgradeAndPurge() async {
        let cache = MPEGMetadata()
        let first = await cache.lookup("v1", timing: false) { try Self.bareVideo(2, timing: $0) }
        XCTAssertEqual(first?.width, 720); XCTAssertNil(first?.seconds)
        let timed = await cache.lookup("v1", timing: true) { try Self.bareVideo(2, timing: $0) }
        XCTAssertEqual(timed?.seconds, 2.0 / 30)
        for timing in [true, false] {
            let hit = await cache.lookup("v1", timing: timing) { _ in XCTFail("Repeated file read"); throw CancellationError() }
            XCTAssertEqual(hit?.seconds, timed?.seconds)
        }
        // What is no MPEG recording is not read again either.
        let other = await cache.lookup("v2", timing: false) { _ in nil }
        XCTAssertNil(other)
        let again = await cache.lookup("v2", timing: true) { _ in XCTFail("Repeated file read"); return nil }
        XCTAssertNil(again)
        cache.purge()
        let cleared = await cache.lookup("v1", timing: true) { _ in throw CancellationError() }
        XCTAssertNil(cleared)
    }

    /// MPEG-1 video without packets, 720 × 480 at 30 pictures a second.
    nonisolated private static func bareVideo(_ pictures: Int, timing: Bool) throws -> MPEGInfo? {
        var data = Data([0, 0, 1, 0xB3, 0x2D, 1, 0xE0, 0x35, 255, 255, 0xE0, 0])
        for _ in 0..<pictures { data.append(contentsOf: [0, 0, 1, 0, 0, 15, 255, 248]) }
        return try MPEGInfo.probe(size: UInt64(data.count), timing: timing) { data.subdata(in: Int($0)..<(Int($0) + $1)) }
    }

    private func image(_ color: UIColor, width: Int = 32, height: Int = 32) -> UIImage {
        let size = CGSize(width: width, height: height), format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            color.setFill(); ctx.fill(CGRect(origin: .zero, size: size))
        }
    }

    func testPhotosStagingBoundAndAdoptionNeverConsumeTheOriginal() async throws {
        var pending = 0, bytes = 0
        let budget = PhotoBatchBudget.bytes
        for input in [1, budget - 1, 4, budget + 1, 0, Int.max] + Array(repeating: 1, count: 100) {
            if PhotoBatchBudget.mustFlush(pending: pending, used: bytes, incoming: input) { pending = 0; bytes = 0 }
            pending += 1; bytes += input
            XCTAssertTrue(pending == 1 || bytes <= budget)
            XCTAssertLessThanOrEqual(pending, PhotoBatchBudget.count)
            if bytes >= budget || pending >= PhotoBatchBudget.count { pending = 0; bytes = 0 }
        }
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("Public"), store = PublicStore(root: root, trash: base.appendingPathComponent("Trash"))
        try await store.prepare()
        let source = base.appendingPathComponent("Photo.png"), content = Data([12, 34, 56])
        try content.write(to: source)
        _ = try await store.save(Data([99]), named: "Photo.png", in: "")
        var received: PickedMedia? = try PickedMedia(staging: source)
        let staged = try XCTUnwrap(received?.url), dir = staged.deletingLastPathComponent()
        let adopted = try await store.adopt(staged, named: staged.lastPathComponent, in: "")
        received = nil
        XCTAssertNotEqual(adopted, "Photo.png")
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Photo.png")), Data([99]))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(adopted)), content)
        XCTAssertEqual(try Data(contentsOf: source), content)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
        var cancelled: PickedMedia? = try PickedMedia(staging: source)
        let discarded = try XCTUnwrap(cancelled?.url)
        cancelled = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: discarded.path))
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

    func testColdGroupDockIsCacheOnlyAndDuplicateCopiesVerifiedPosterBytes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root), loader = ThumbnailLoader.shared, side = ThumbnailLoader.dockSide
        await model.start(); await model.loadPictureGroups()
        // No original image can be decoded. A cached frame must still appear on the first
        // stage publication, and a duplicate must preserve it without reopening the file.
        let path = try await model.publicStore.save(Data([1, 2, 3]), named: "Cold.png", in: "Projects")
        let listed = try await model.publicStore.list("Projects")
        let entry = AppModel.entry(try XCTUnwrap(listed.first { $0.path == path }))
        var member = PictureGroupMember(source: PlaylistReference(path: path, identity: entry.publicIdentity), name: entry.name, kind: "image", playlistID: UUID())
        let framed = ThumbnailChoice.still(at: 0, crop: .init(x: 0.25, y: 0.25, width: 0.5, height: 0.5))
        member.photoArtwork = framed.encoded()
        let unused = PictureGroupMember(source: member.source, name: entry.name, kind: "image")
        let group = PictureGroup(name: "Cached", members: [member, unused])
        try PictureGroups.validate([group], privateMode: false)
        let roundTrip = try JSONDecoder().decode(PictureGroup.self, from: JSONEncoder().encode(group))
        XCTAssertEqual(roundTrip.members[0].photoArtwork, member.photoArtwork)
        var bad = group; bad.members[0].photoArtwork = Data([0, 1])
        XCTAssertThrowsError(try PictureGroups.validate([bad], privateMode: false))
        let icon = entry.savedGroupIcon(group: group.id, member: member)
        let absent = entry.savedGroupIcon(group: group.id, member: unused)
        func key(_ value: ExplorerEntry) -> ThumbnailSlot {
            ThumbnailSlot(item: ThumbnailLoader.item(value), slot: "s128", variant: ThumbnailLoader.variant(value))
        }
        let bytes = try XCTUnwrap(image(.red, width: side, height: side).pngData())
        let packet = ThumbnailPacket(frames: [bytes], duration: nil).parts
        loader.store.write(packet, key: key(icon), in: .shared)
        var cleanup = [icon, absent]
        defer {
            for value in cleanup { loader.store.forget(item: ThumbnailLoader.item(value), in: .shared) }
            model.stage.closeAll(); loader.purge(); try? FileManager.default.removeItem(at: root)
        }
        model.savePictureGroups([group]); await model.pictureGroupSave?.value
        loader.purge()
        XCTAssertNil(loader.cached(icon, bucket: side, session: model.presentationID))
        model.openPictureGroup(group.id, replacing: true, shelf: true)
        let deadline = ContinuousClock.now + .seconds(8)
        while model.stage.items.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.stage.items.count, 2)
        let styled = try XCTUnwrap(model.stage.items.values.first { $0.groupPoster?.member == member.id }?.groupPosterEntry)
        XCTAssertEqual(styled.thumbnail, framed)
        XCTAssertNil(entry.thumbnail, "A group must not change the source or album to save its own poster")
        XCTAssertEqual(key(styled), key(icon))
        XCTAssertTrue(model.stage.items.values.allSatisfy { $0.needsGroupSource && !$0.displayStarted && $0.file.reader == nil })
        XCTAssertNotNil(loader.cached(icon, bucket: side, session: model.presentationID), "Cached before the first shelf is published")
        XCTAssertNil(loader.cached(absent, bucket: side, session: model.presentationID))
        XCTAssertEqual(loader.store.read(key(icon), in: .shared), packet)
        XCTAssertNil(loader.store.read(key(absent), in: .shared), "Restoring a shelf must never generate missing cache files")
        model.duplicatePictureGroup(group.id)
        let copy = try XCTUnwrap(model.pictureGroups.first { $0.id != group.id })
        let duplicate = entry.savedGroupIcon(group: copy.id, member: copy.members[0])
        cleanup.append(contentsOf: copy.members.map { entry.savedGroupIcon(group: copy.id, member: $0) })
        let copyDeadline = ContinuousClock.now + .seconds(8)
        while loader.store.read(key(duplicate), in: .shared) == nil, ContinuousClock.now < copyDeadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(loader.store.read(key(duplicate), in: .shared), packet,
                       "A duplicate copies the validated encoded packet rather than re-encoding the source")
        XCTAssertEqual(loader.store.read(key(icon), in: .shared), packet)
    }

    func testSlowDockCacheCannotPreventPresentation() async {
        let (gate, release) = AsyncStream<Void>.makeStream()
        let read = expectation(description: "background cache reader finishes")
        let watchdog = Task {
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            release.finish()
        }
        defer { watchdog.cancel() }
        var finished = false
        await DockFirstFrame.prime(within: .milliseconds(10)) {
            for await _ in gate {}
            finished = true; read.fulfill()
        }
        XCTAssertFalse(finished, "Publishing the group must not wait for a stalled disk read")
        release.finish()
        await fulfillment(of: [read], timeout: 2)
    }

    func testGroupRestorePrimesOnlyVisibleShelfRowsAndStack() {
        let members = (0..<64).map { i in
            PictureGroupMember(source: PlaylistReference(path: "Projects/f\(i).mp4"), name: "f\(i).mp4", kind: i == 2 ? "audio" : "video")
        }
        let limited = AppModel.firstDockPosters(in: members, deferred: Set(members.map(\.id)))
        XCTAssertEqual(limited.map(\.id), [63, 62, 61, 0, 1, 3, 4, 5].map { members[$0].id })
        let two = AppModel.firstDockPosters(in: members, deferred: [members[7].id, members[11].id])
        XCTAssertEqual(two.map(\.id), [members[11].id, members[7].id])
        XCTAssertTrue(AppModel.firstDockPosters(in: members, deferred: []).isEmpty)
    }

    /// The window of the editor and the thumbnail made from it show the same pixels, bars included.
    func testEditorWindowAndSavedPixelsAgreeForHorizontalAndVerticalMatte() async throws {
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.preferredRange = .standard
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene), window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 200, height: 200); window.windowLevel = .alert + 1; window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        func rgb(_ frame: CGImage, _ x: Int, _ y: Int) throws -> [Int] {
            let sample = try XCTUnwrap(frame.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
            let ctx = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            ctx.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            let bytes = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
            return [Int(bytes[0]), Int(bytes[1]), Int(bytes[2])]
        }
        for horizontal in [true, false] {
            let size = horizontal ? CGSize(width: 80, height: 40) : CGSize(width: 40, height: 80)
            let source = try XCTUnwrap(UIGraphicsImageRenderer(size: size, format: format).image { ctx in
                UIColor.green.setFill(); ctx.fill(CGRect(origin: .zero, size: size))
                UIColor.red.setFill(); ctx.fill(horizontal ? CGRect(x: 0, y: 0, width: 80, height: 10) : CGRect(x: 0, y: 0, width: 10, height: 80))
                UIColor.blue.setFill(); ctx.fill(horizontal ? CGRect(x: 0, y: 30, width: 80, height: 10) : CGRect(x: 30, y: 0, width: 10, height: 80))
            }.cgImage)
            let aspect = size.width / size.height, placement = CropPlacement(zoom: CropPlacement.minimumZoom(aspect: aspect))
            for matte: ThumbnailCrop.Matte in [.adaptive, .black] {
                let frame = try XCTUnwrap(SquareRenderer.render(source, crop: placement.crop(aspect: aspect, matte: matte), side: 180))
                let stage = FramingStage(aspect: aspect, placement: .constant(placement), matte: matte, edges: ThumbnailEdges(source)) { Image(decorative: source, scale: 1).resizable() }
                let host = UIHostingController(rootView: stage.frame(width: 200, height: 200)); host.safeAreaRegions = []
                window.rootViewController = host; host.view.frame = CGRect(x: 0, y: 0, width: 200, height: 200); host.view.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(150))
                let preview = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 200, height: 200), format: format).image { _ in
                    host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
                }.cgImage)
                for (distance, channel) in [(10, 0), (90, 1), (169, 2)] {
                    let x = horizontal ? 95 : distance, y = horizontal ? distance : 95
                    let saved = try rgb(frame, x, y), shown = try rgb(preview, x + 10, y + 10)
                    for n in 0..<3 { XCTAssertLessThanOrEqual(abs(shown[n] - saved[n]), 12, "The window must match the actual thumbnail") }
                    if matte == .adaptive || distance == 90 { XCTAssertGreaterThan(saved[channel], 200) }
                    else { XCTAssertLessThan(saved.max() ?? 255, 10, "Black bars must be opaque black") }
                }
            }
        }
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
        // The same frames, back and forth and twice as fast: another order, nothing new to draw.
        let set = FrameSet(frames: try [UIColor.red, .green, .blue].map { try XCTUnwrap(image($0).cgImage) }, interval: 1)
        func shown() -> Int? { set.frames.firstIndex { $0 === (tile.layer.contents as AnyObject?) } }
        tile.set(set); XCTAssertEqual(shown(), 0); XCTAssertEqual(tile.frameInterval, 1)
        tile.set(set, motion: LiveMotion(backAndForth: true, speed: .double)); XCTAssertEqual(tile.frameInterval, 0.5)
        _ = tile.advance(at: 200)
        let order = (1...6).map { step -> Int? in _ = tile.advance(at: 200.01 + Double(step) * 0.5); return shown() }
        XCTAssertEqual(order, [1, 2, 1, 0, 1, 2])
        tile.resetToFirst(); XCTAssertEqual(shown(), 0, "Reduce Motion rests on the first frame")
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

    func testCopiedCustomThumbnailGetsSeparateColdSlotAndRenamedFileKeepsItsSlot() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("Public"), store = PublicStore(root: root, trash: base.appendingPathComponent("Trash"))
        try await store.prepare()
        let path = try await store.save(Data([1]), named: "Picture.jpg", in: "")
        let choice = ThumbnailChoice.still(at: 0, crop: .centered(aspect: 2))
        try store.setThumbnail(path, choice: choice)
        let copyPath = try await store.transfer(path, to: "", copy: true)
        let listed = try await store.list()
        func key(_ item: PublicEntry) -> ThumbnailSlot {
            let entry = AppModel.entry(item)
            return ThumbnailSlot(item: ThumbnailLoader.item(entry), slot: "s128", variant: ThumbnailLoader.variant(entry))
        }
        let original = try XCTUnwrap(listed.first { $0.path == path }), copy = try XCTUnwrap(listed.first { $0.path == copyPath })
        XCTAssertEqual(original.thumbnail, choice); XCTAssertEqual(copy.thumbnail, choice)
        let originalKey = key(original), copyKey = key(copy)
        XCTAssertNotEqual(originalKey.item, copyKey.item)
        let disk = base.appendingPathComponent("Cache"), first = ThumbnailStore(root: disk)
        first.write([Data([1])], key: originalKey, in: .shared); first.write([Data([2])], key: copyKey, in: .shared)
        let cold = ThumbnailStore(root: disk)
        XCTAssertEqual(cold.read(originalKey, in: .shared), [Data([1])]); XCTAssertEqual(cold.read(copyKey, in: .shared), [Data([2])])
        let renamedPath = try await store.rename(path, to: "Renamed.jpg")
        let updated = try await store.list()
        let renamed = try XCTUnwrap(updated.first { $0.path == renamedPath })
        XCTAssertEqual(key(renamed).item, originalKey.item)
        cold.forget(item: copyKey.item, in: .shared); XCTAssertEqual(cold.read(originalKey, in: .shared), [Data([1])])
    }

    func testScopedCancellationDiscardsLateCompletionWithoutInterruptingOtherTiles() async {
        let jobs = SharedJobs<Int>(), started = expectation(description: "both source jobs started"); started.expectedFulfillmentCount = 2
        let a = ThumbnailOwner(space: "public", item: "A", variant: "old")
        let b = ThumbnailOwner(space: "public", item: "B", variant: "same")
        let first = Task { await jobs.value("a", owner: a) {
            started.fulfill(); try? await Task.sleep(for: .seconds(3)); return 1
        } }
        let second = Task { await jobs.value("b", owner: b) {
            started.fulfill(); try? await Task.sleep(for: .milliseconds(200)); return 2
        } }
        await fulfillment(of: [started], timeout: 5)
        jobs.cancel { $0 == a }
        let old = await first.value, kept = await second.value
        XCTAssertNil(old); XCTAssertEqual(kept, 2)
    }

    func testPublicClipProjectInsideOpenVaultRejectsPrivateAudioAndWrongKinds() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root); await model.start(); try await model.openTestVault()
        let project = ClipProject(model: model, privateLibrary: false)
        let secret = try await model.vault.importData(Data([1]), name: "Sound.m4a", parent: nil)
        let privateEntry = AppModel.entry(secret)
        var item = ExplorerEntry(id: "a", name: "a.m4a", kind: .audio, size: 1, modified: .now, publicPath: "a.m4a")
        XCTAssertTrue(project.accepts(item, kind: .audio)); XCTAssertFalse(project.accepts(privateEntry, kind: .audio))
        await project.setSoundtrack(privateEntry)
        XCTAssertNil(project.soundtrack); XCTAssertNil(project.problem)
        item.kind = .image; await project.setSoundtrack(item)
        XCTAssertNil(project.soundtrack); XCTAssertNil(project.problem)
        project.stop(); XCTAssertFalse(project.accepts(privateEntry, kind: .audio))
    }

    func testSeekableGIFUsesPublicOrPrivateInputWithBoundedFramesAndVariableDelays() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let data = NSMutableData()
        let writer = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.gif.identifier as CFString, 3, nil))
        for (i, color) in [UIColor.red, .green, .blue].enumerated() {
            let cg = try XCTUnwrap(image(color, width: 64, height: 32).cgImage)
            CGImageDestinationAddImage(writer, cg, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: Double(i + 1) / 10]] as CFDictionary)
        }
        XCTAssertTrue(CGImageDestinationFinalize(writer))
        let path = base.appendingPathComponent("public.gif"); try (data as Data).write(to: path)
        let publicEntry = ExplorerEntry(id: "public.gif", name: "public.gif", kind: .image, size: Int64(data.length), modified: .now, publicPath: "public.gif")
        let plain = GIFFrameSource(file: OpenFile(entry: publicEntry, url: path))
        let vault = VaultStore(root: base.appendingPathComponent("Private"), keys: MemoryDeviceKeyStore()); try await vault.setup(passcode: "2468")
        let member = try await vault.importData(data as Data, name: "Private.gif", parent: nil)
        let reader = try await vault.reader(for: member.id)
        let sealed = GIFFrameSource(file: OpenFile(entry: AppModel.entry(member), reader: reader))
        for source in [plain, sealed] {
            let decoded = await source.frame(at: 2, maxSide: 16)
            let frame = try XCTUnwrap(decoded)
            XCTAssertEqual(frame.count, 3); XCTAssertEqual(frame.index, 2); XCTAssertEqual(frame.image.width, 16)
            XCTAssertEqual(frame.canvasSize, CGSize(width: 64, height: 32)); XCTAssertEqual(frame.delay, 0.3, accuracy: 0.02)
            let beyond = await source.frame(at: 3, maxSide: 16); XCTAssertNil(beyond)
            await source.discardCachedInput()
            let after = await source.frame(at: 0, maxSide: 8); XCTAssertEqual(after?.image.width, 8)
        }
        // Cancelled presentation tasks cannot publish a frame or poison the
        // cached native parser; a new request for the same input still works.
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await sealed.frame(at: 1, maxSide: 16)
        }
        let hidden = await cancelled.value; XCTAssertNil(hidden)
        let resumed = await sealed.frame(at: 1, maxSide: 16); XCTAssertEqual(resumed?.index, 1)
        await vault.release(reader)
        let revokedPoster = await sealed.frame(at: 0, maxSide: 8); XCTAssertNil(revokedPoster)
        let revokedFrame = await sealed.frame(at: 1, maxSide: 16); XCTAssertNil(revokedFrame)
        let stillPlain = await plain.frame(at: 0, maxSide: 8); XCTAssertEqual(stillPlain?.index, 0)
        let files = try FileManager.default.contentsOfDirectory(atPath: base.path)
        XCTAssertEqual(Set(files), ["public.gif", "Private"], "File-backed preview creates no plaintext sibling")
    }

    /// A valid one-page PDF with an optional sparse gap in front of the reference
    /// table. PDF readers can seek straight to it without scanning the gap.
    private func makePDF(at url: URL, xrefAt: UInt64? = nil) throws {
        var body = Data("%PDF-1.4\n".utf8), offsets = [0]
        let paint = "0 0 1 rg 0 0 120 200 re f\n"
        let objects = ["<< /Type /Catalog /Pages 2 0 R >>", "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
                       "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 120 200] /Resources << >> /Contents 4 0 R >>",
                       "<< /Length \(paint.utf8.count) >>\nstream\n" + paint + "endstream"]
        for (i, value) in objects.enumerated() {
            offsets.append(body.count); body.append(Data("\(i + 1) 0 obj\n\(value)\nendobj\n".utf8))
        }
        let xref = max(UInt64(body.count), xrefAt ?? 0)
        let rows = offsets.dropFirst().map { String(format: "%010d 00000 n \n", $0) }.joined()
        let tail = "xref\n0 5\n0000000000 65535 f \n" + rows + "trailer\n<< /Size 5 /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n"
        try body.write(to: url)
        let handle = try FileHandle(forWritingTo: url); defer { try? handle.close() }
        try handle.seek(toOffset: xref); try handle.write(contentsOf: Data(tail.utf8))
    }

    func testURLBackedLargePDFAndSeekablePrivatePosterDoNotNeedPlaintextStaging() async throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let large = root.appendingPathComponent("Large.pdf")
        try makePDF(at: large, xrefAt: 257 * 1_048_576)
        let entry = ExplorerEntry(id: "Large.pdf", name: "Large.pdf", kind: .pdf, size: 257 * 1_048_576 + 200, modified: .now, publicPath: "Large.pdf")
        let file = OpenFile(entry: entry, url: large)
        guard case .native(let document) = try await PDFPresentation.open(file) else { return XCTFail("Large public PDF must stay native and URL-backed") }
        XCTAssertEqual(document.document.pageCount, 1)
        XCTAssertEqual(document.document.documentURL?.resolvingSymlinksInPath().standardizedFileURL, large.resolvingSymlinksInPath().standardizedFileURL)
        let tiny = root.appendingPathComponent("Small.pdf"); try makePDF(at: tiny)
        XCTAssertEqual(DocumentRendering.firstPage(OpenFile(entry: entry, url: tiny), side: 96)?.width, 96)
        let encryptedFixture = root.appendingPathComponent("Source.pdf")
        try makePDF(at: encryptedFixture, xrefAt: 65 * 1_048_576)
        let vault = VaultStore(root: root.appendingPathComponent("Private"), keys: MemoryDeviceKeyStore()); try await vault.setup(passcode: "2468")
        let member = try await vault.importFile(encryptedFixture, parent: nil), reader = try await vault.reader(for: member.id)
        try fm.removeItem(at: encryptedFixture)
        let privateFile = OpenFile(entry: AppModel.entry(member), reader: reader)
        guard case .paged(let pages) = try await PDFPresentation.open(privateFile) else { return XCTFail("Large private PDF must use authenticated ranges") }
        XCTAssertEqual(pages.pageCount, 1)
        let full = try await pages.image(page: 1, pixels: 768)
        XCTAssertEqual(full.height, 768); XCTAssertEqual(full.width, 460)
        let info = try await MetadataReader.pdf(privateFile).flatMap(\.rows)
        XCTAssertTrue(info.contains(InfoRow(label: "Pages", value: "1")))
        XCTAssertTrue(info.contains(InfoRow(label: "Version", value: "PDF 1.4")))
        let poster = try await BackgroundWork.run { DocumentRendering.firstPage(privateFile, side: 128) }
        XCTAssertEqual(poster?.width, 128); XCTAssertEqual(poster?.height, 128)
        let cancelled = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return DocumentRendering.firstPage(privateFile, side: 128)
        }.value
        XCTAssertNil(cancelled)
        await vault.release(reader)
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: root.path)), ["Large.pdf", "Small.pdf", "Private"])
    }

    func testQuickLookLeaseDeletesItsTemporaryDirectoryOnDiscardFailureAndCancellation() async throws {
        let fm = FileManager.default, base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: base) }
        let temp = base.appendingPathComponent("Preview")
        let vault = VaultStore(root: base.appendingPathComponent("Vault"), keys: MemoryDeviceKeyStore()); try await vault.setup(passcode: "2468")
        let bytes = Data([7, 8, 9]), member = try await vault.importData(bytes, name: "Note.docx", parent: nil)
        let reader = try await vault.reader(for: member.id), file = OpenFile(entry: AppModel.entry(member), reader: reader)
        var lease: ProtectedPreviewFile? = try await ProtectedPreviewFile.make(file, root: temp)
        let destination = try XCTUnwrap(lease?.url)
        XCTAssertEqual(try Data(contentsOf: destination), bytes)
        lease = nil
        XCTAssertFalse(fm.fileExists(atPath: destination.deletingLastPathComponent().path))
        let result = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try? await ProtectedPreviewFile.make(file, root: temp)
        }.value
        XCTAssertNil(result)
        await vault.release(reader)
        do { _ = try await ProtectedPreviewFile.make(file, root: temp); XCTFail("Closed reader must fail") } catch {}
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: temp.path).isEmpty)
    }
}
