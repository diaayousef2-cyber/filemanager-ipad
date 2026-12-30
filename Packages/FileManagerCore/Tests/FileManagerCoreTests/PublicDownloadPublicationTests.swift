import Foundation
import XCTest
@testable import FileManagerCore

final class PublicDownloadPublicationTests: XCTestCase {
    private enum Interrupted: Error { case stop }

    private struct Fixture {
        let root: URL, library: URL, job: URL, store: PublicStore
        let id = UUID()
        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            library = root.appendingPathComponent("Public")
            job = root.appendingPathComponent("Transfers/" + id.uuidString)
            try FileManager.default.createDirectory(at: job, withIntermediateDirectories: true)
            store = PublicStore(root: library, trash: root.appendingPathComponent("trash"))
        }
        func close() { try? FileManager.default.removeItem(at: root) }
    }

    func testPrepareRenameAndDirectoryFlushInterruptionsAreIdempotent() async throws {
        let bytes = Data("the only copy of a finished download".utf8)
        for step in [PublicStore.PublicationStep.prepared, .renamed, .flushed] {
            let f = try Fixture(); defer { f.close() }; try await f.store.prepare()
            let original = f.job.appendingPathComponent("data")
            try bytes.write(to: original)
            let identity = try XCTUnwrap(PublishedDownload.identity(at: original))
            do {
                _ = try await f.store.publishDownload(staged: "data", bytes: Int64(bytes.count), named: "final.bin", in: "Downloads", job: f.job, output: f.id) { phase in
                    if phase == step { throw Interrupted.stop }
                }
                XCTFail("Expected interrupted publication")
            } catch Interrupted.stop {}
            XCTAssertEqual(FileManager.default.fileExists(atPath: original.path), step == .prepared)
            let reopened = PublicStore(root: f.library, trash: f.root.appendingPathComponent("trash"))
            for _ in 0..<2 {
                let result = try await reopened.recoverDownload(in: f.job, output: f.id)
                XCTAssertEqual(result?.path, "Downloads/final.bin"); XCTAssertEqual(result?.identity, identity)
            }
            let entries = try await reopened.list("Downloads")
            XCTAssertEqual(entries.map(\.name), ["final.bin"])
            XCTAssertEqual(try Data(contentsOf: f.library.appendingPathComponent("Downloads/final.bin")), bytes)
        }
    }

    func testCollisionCanChooseAnotherNameOnlyWhileTheVerifiedSourceSurvives() async throws {
        let f = try Fixture(); defer { f.close() }; try await f.store.prepare()
        let data = Data("download".utf8), foreign = Data("someone else's file".utf8)
        let original = f.job.appendingPathComponent("data")
        try data.write(to: original)
        do {
            _ = try await f.store.publishDownload(staged: "data", bytes: Int64(data.count), named: "Video.mp4", in: "Downloads", job: f.job, output: f.id) { step in
                if step == .prepared { throw Interrupted.stop }
            }
            XCTFail("Expected interruption")
        } catch Interrupted.stop {}
        let userFile = f.library.appendingPathComponent("Downloads/Video.mp4")
        try foreign.write(to: userFile)
        let recovered = try await f.store.recoverDownload(in: f.job, output: f.id)
        XCTAssertEqual(recovered?.path, "Downloads/Video (1).mp4")
        let published = f.library.appendingPathComponent("Downloads/Video (1).mp4")
        XCTAssertEqual(try Data(contentsOf: userFile), foreign); XCTAssertEqual(try Data(contentsOf: published), data)
        let edited = Data("in-place edit after publication".utf8)
        let handle = try FileHandle(forWritingTo: published); try handle.truncate(atOffset: 0); try handle.write(contentsOf: edited); try handle.close()
        let same = try await f.store.recoverDownload(in: f.job, output: f.id)
        XCTAssertEqual(same?.identity, recovered?.identity)
        let moved = f.library.appendingPathComponent("Downloads/My video.mp4")
        try FileManager.default.moveItem(at: published, to: moved)
        try foreign.write(to: published)
        do { _ = try await f.store.recoverDownload(in: f.job, output: f.id); XCTFail("Unrelated replacement accepted") }
        catch let error as FMError { if case .unsupported = error {} else { XCTFail("Unexpected error: \(error)") } }
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        XCTAssertEqual(try Data(contentsOf: moved), edited); XCTAssertEqual(try Data(contentsOf: published), foreign)
        let remaining = try await f.store.list("Downloads")
        XCTAssertEqual(remaining.count, 3)
    }

    func testDestinationDirectoryReplacementKeepsTheOnlyStagedCopy() async throws {
        let f = try Fixture(); defer { f.close() }; try await f.store.prepare()
        let data = Data("belongs in the originally chosen folder".utf8)
        let staged = f.job.appendingPathComponent("data"), target = f.library.appendingPathComponent("Downloads")
        try data.write(to: staged)
        do {
            _ = try await f.store.publishDownload(staged: "data", bytes: Int64(data.count), named: "Document.txt", in: "Downloads", job: f.job, output: f.id) { step in
                if step == .prepared {
                    try FileManager.default.moveItem(at: target, to: f.library.appendingPathComponent("Moved"))
                    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
                }
            }
            XCTFail("A replacement folder was used without the person's knowledge")
        } catch let error as FMError { if case .unsupported = error {} else { XCTFail("Unexpected failure: \(error)") } }
        XCTAssertEqual(try Data(contentsOf: staged), data)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
    }

    /// Stopped before the file was in its place, and the folder is another one or gone since: the file goes into the present folder.
    func testAFolderThatWentAwayDoesNotHoldAFinishedDownload() async throws {
        for replaced in [true, false] {
            let f = try Fixture(); defer { f.close() }; try await f.store.prepare()
            let data = Data("finished".utf8), target = f.library.appendingPathComponent("Downloads")
            try data.write(to: f.job.appendingPathComponent("data"))
            do {
                _ = try await f.store.publishDownload(staged: "data", bytes: Int64(data.count), named: "a.txt", in: "Downloads", job: f.job, output: f.id) { if $0 == .prepared { throw Interrupted.stop } }
                XCTFail("Expected interruption")
            } catch Interrupted.stop {}
            try FileManager.default.removeItem(at: target)
            if replaced { try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false) }
            let earlier = try await f.store.recoverDownload(in: f.job, output: f.id)
            XCTAssertNil(earlier)
            try await f.store.prepare()
            let saved = try await f.store.publishDownload(staged: "data", bytes: Int64(data.count), named: "a.txt", in: "Downloads", job: f.job, output: f.id)
            XCTAssertEqual(saved.path, "Downloads/a.txt")
            XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("a.txt")), data)
            let again = try await f.store.recoverDownload(in: f.job, output: f.id)
            XCTAssertEqual(again?.identity, saved.identity)
        }
    }

    func testConcurrentIndependentPublishersNeverOverwriteASibling() async throws {
        let f = try Fixture(); defer { f.close() }; try await f.store.prepare()
        let n = 8
        let publications = try await withThrowingTaskGroup(of: (PublishedDownload, Data).self) { tasks in
            for i in 0..<n {
                let id = UUID(), job = f.job.deletingLastPathComponent().appendingPathComponent(id.uuidString)
                let library = f.library, trash = f.root.appendingPathComponent("trash")
                tasks.addTask {
                    let independent = PublicStore(root: library, trash: trash)
                    try FileManager.default.createDirectory(at: job, withIntermediateDirectories: false)
                    let content = Data("independent download \(i)".utf8)
                    try content.write(to: job.appendingPathComponent("data"))
                    let saved = try await independent.publishDownload(staged: "data", bytes: Int64(content.count), named: "Same.bin", in: "Downloads", job: job, output: id)
                    return (saved, content)
                }
            }
            var result: [(PublishedDownload, Data)] = []
            for try await item in tasks { result.append(item) }
            return result
        }
        XCTAssertEqual(Set(publications.map { $0.0.path }).count, n)
        for (result, bytes) in publications {
            XCTAssertEqual(try Data(contentsOf: f.library.appendingPathComponent(result.path)), bytes)
        }
    }

    func testWebKitReceivesExactlyOneDurablePromotionWithoutTrustingThePartialBody() async throws {
        let f = try Fixture(); defer { f.close() }; try await f.store.prepare()
        let part = f.job.appendingPathComponent("web-receiving")
        let body = Data("posted exactly once".utf8)
        try body.write(to: part)
        let before = try XCTUnwrap(PublishedDownload.identity(at: part))
        XCTAssertNil(try PublicStore.readyWebDownloadBytes(in: f.job))
        try PublicStore.confirmWebDownload(in: f.job)
        XCTAssertEqual(try PublicStore.readyWebDownloadBytes(in: f.job), Int64(body.count))
        XCTAssertFalse(FileManager.default.fileExists(atPath: part.path))
        let result = try await f.store.publishDownload(staged: "web-ready", bytes: Int64(body.count), named: "Form.pdf", in: "Downloads", job: f.job, output: f.id)
        XCTAssertEqual(result.identity, before); XCTAssertEqual(try Data(contentsOf: f.library.appendingPathComponent(result.path)), body)
    }

    func testOriginalsReuseSparseTrackIndicesAndPublishTheGroupAsOneRename() async throws {
        let f = try Fixture(); defer { f.close() }; try await f.store.prepare()
        let audio = Data("track seven".utf8), video = Data("track two".utf8)
        let tracks = [OriginalDownloadTrack(index: 2, name: "Video.webm", bytes: Int64(video.count)),
                      OriginalDownloadTrack(index: 7, name: "Audio 1.aac", bytes: Int64(audio.count))]
        let v = f.job.appendingPathComponent("t2"), a = f.job.appendingPathComponent("t7"), stage = f.job.appendingPathComponent("originals")
        try video.write(to: v); try audio.write(to: a)
        // Interrupted while preparing the first link: no public folder yet.
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
        try FileManager.default.linkItem(at: v, to: stage.appendingPathComponent("Video.webm"))
        let total = try PublicStore.stageDownloadOriginals(tracks, in: f.job)
        XCTAssertEqual(total, Int64(video.count + audio.count)); XCTAssertEqual(try PublicStore.stageDownloadOriginals(tracks, in: f.job), total)
        let empty = try await f.store.list("Downloads"); XCTAssertTrue(empty.isEmpty)
        let published = try await f.store.publishDownload(staged: "originals", bytes: total, named: "Show", in: "Downloads", job: f.job, output: f.id)
        XCTAssertTrue(published.directory)
        let group = f.library.appendingPathComponent("Downloads/Show")
        XCTAssertEqual(PublishedDownload.identity(at: v), PublishedDownload.identity(at: group.appendingPathComponent("Video.webm")))
        XCTAssertEqual(PublishedDownload.identity(at: a), PublishedDownload.identity(at: group.appendingPathComponent("Audio 1.aac")))
        XCTAssertEqual(try Data(contentsOf: group.appendingPathComponent("Audio 1.aac")), audio)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stage.path))
    }
}
