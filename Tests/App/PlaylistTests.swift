import XCTest
import UIKit
@testable import FileManager
import FileManagerCore

@MainActor final class PlaylistTests: XCTestCase {

    func testOpeningSavedShelfDefersPrivateReadersAndQueuesWithoutDroppingTheQueue() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start(); try await model.openTestVault()
        defer { model.stage.closeAll(); model.lock(); try? FileManager.default.removeItem(at: root) }
        let data = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 24)).pngData { ctx in
            UIColor.green.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 24))
        }
        let first = try await model.vault.importData(data, name: "One.png", parent: nil)
        let second = try await model.vault.importData(data, name: "Two.png", parent: nil)
        let refs = [PlaylistReference(item: first.id), PlaylistReference(item: second.id)]
        let member = PictureGroupMember(source: refs[0], name: first.name, kind: "image", queue: refs)
        let group = PictureGroup(name: "Deferred shelf", members: [member])
        await model.loadPictureGroups()
        model.savePictureGroups([group]); await model.pictureGroupSave?.value
        model.openPictureGroup(group.id, replacing: true, shelf: true)
        let deadline = Date().addingTimeInterval(10)
        while model.stage.items.isEmpty, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let hidden = try XCTUnwrap(model.stage.items.values.first)
        XCTAssertTrue(hidden.needsGroupSource); XCTAssertNil(hidden.file.reader); XCTAssertFalse(hidden.displayStarted)
        XCTAssertEqual(hidden.deferredQueue, refs); XCTAssertEqual(model.stage.groupMembers().members.first?.queue, refs)
        XCTAssertEqual(model.stage.snapshot()?.items.first?.queue, [first.id, second.id])
        model.stage.restore(hidden.id)
        let finish = Date().addingTimeInterval(10)
        while Date() < finish {
            if let shown = model.stage.item(hidden.id), !shown.needsGroupSource, shown.deferredQueue == nil, shown.image != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let shown = try XCTUnwrap(model.stage.item(hidden.id))
        XCTAssertFalse(shown.needsGroupSource); XCTAssertNotNil(shown.file.reader)
        XCTAssertEqual(shown.queue.compactMap(\.vaultID), [first.id, second.id]); XCTAssertNotNil(shown.image)
    }

    func testAlbumAliasRebuildsOnlyItsOwnRowsNotSourceMetadata() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start(); await model.loadPlaylists()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = try await model.publicStore.save(Data([1]), named: "Media.txt", in: "Projects")
        let listed = try await model.publicStore.list("Projects"), entry = AppModel.entry(try XCTUnwrap(listed.first { $0.path == path }))
        model.createAlbum("One", parent: nil, adding: [entry]); model.createAlbum("Two", parent: nil, adding: [entry])
        let owner = try XCTUnwrap(model.playlists.first { $0.name == "One" }), other = try XCTUnwrap(model.playlists.first { $0.name == "Two" })
        let rows = model.albumRowRevisions, sources = model.albumSourceRevisions
        let ref = try XCTUnwrap(owner.entries.first)
        model.changeAlbum(owner.id) { $0.setStyle(AlbumShortcutStyle(source: ref, alias: "Caption")) }
        XCTAssertNotEqual(model.albumRowRevisions[owner.id], rows[owner.id]); XCTAssertEqual(model.albumRowRevisions[other.id], rows[other.id])
        XCTAssertEqual(model.albumSourceRevisions, sources)
        model.changeAlbum(owner.id) { $0.name = "Renamed" }
        XCTAssertEqual(model.albumRowRevisions[other.id], rows[other.id])
        await model.playlistSave?.value
    }

    func testShelvedGroupOpensNoFullMediaUntilRevealAndKeepsPosterAndResumeIntentAcrossLock() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start(); try await model.openTestVault()
        let stage = model.stage
        defer { stage.closeAll(); model.lock(); try? FileManager.default.removeItem(at: root) }
        let imageURL = root.appendingPathComponent("shelf.png"), clipURL = root.appendingPathComponent("shelf.mp4")
        let data = UIGraphicsImageRenderer(size: CGSize(width: 128, height: 96)).pngData { context in
            UIColor.red.setFill(); context.fill(CGRect(x: 0, y: 0, width: 128, height: 96))
        }
        try data.write(to: imageURL); try Data([1, 2, 3]).write(to: clipURL)
        let photo = AppModel.entry(try await model.vault.importFile(imageURL, name: "shelf.png", parent: nil))
        let clip = AppModel.entry(try await model.vault.importFile(clipURL, name: "shelf.mp4", parent: nil))
        let left = PictureGroupMember(source: PlaylistReference(item: try XCTUnwrap(photo.vaultID)), name: photo.name, kind: "image")
        let right = PictureGroupMember(source: PlaylistReference(item: try XCTUnwrap(clip.vaultID)), name: clip.name, kind: "video")
        let group = PictureGroup(name: "Shelf", members: [left, right])
        let leftFile = try await model.open(photo), rightFile = try await model.open(clip)
        stage.openGroup(group, files: [left.id: (leftFile, [photo]), right.id: (rightFile, [clip])], replacing: false, shelf: true)
        let leftItem = try XCTUnwrap(stage.items.values.first(where: { $0.kind == .image }))
        let rightItem = try XCTUnwrap(stage.items.values.first(where: { $0.kind == .video }))
        let savedIcon = try XCTUnwrap(leftItem.groupPosterEntry?.thumbnailIdentity)
        XCTAssertFalse(leftItem.displayStarted); XCTAssertFalse(rightItem.displayStarted)
        XCTAssertFalse(stage.maintenanceClockActive, "A shelf-only group must not wake the app every second")
        stage.setSleep(.minutes(5)); XCTAssertTrue(stage.maintenanceClockActive)
        stage.setSleep(nil); XCTAssertFalse(stage.maintenanceClockActive)
        XCTAssertNil(rightItem.playback?.asset); XCTAssertNil(leftItem.image); XCTAssertNil(leftItem.poster)
        XCTAssertTrue(leftItem.resumeWhenShown)
        // Restoring under the privacy curtain must not consume the original play intent.
        stage.setCovered(true, everything: true); stage.restore(leftItem.id)
        XCTAssertFalse(leftItem.displayStarted); XCTAssertTrue(leftItem.resumeWhenShown)
        stage.setCovered(false)
        let deadline = Date().addingTimeInterval(8)
        while leftItem.image == nil, leftItem.error == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(leftItem.image); XCTAssertFalse(leftItem.imagePaused); XCTAssertFalse(stage.maintenanceClockActive, "one photo without an album's slideshow needs no clock")
        XCTAssertFalse(rightItem.displayStarted); XCTAssertNil(rightItem.playback?.asset)
        stage.minimize(leftItem.id)
        XCTAssertFalse(stage.maintenanceClockActive); XCTAssertNil(leftItem.image); XCTAssertNil(leftItem.poster, "A shelf poster must not alias the full bitmap")
        let snapshot = try XCTUnwrap(stage.snapshot())
        stage.closeAll()
        await stage.restore(snapshot) { true }
        let restored = try XCTUnwrap(stage.item(leftItem.id))
        XCTAssertFalse(restored.displayStarted); XCTAssertTrue(restored.resumeWhenShown)
        XCTAssertEqual(restored.groupPosterEntry?.thumbnailIdentity, savedIcon)
        XCTAssertFalse(try XCTUnwrap(stage.item(rightItem.id)).displayStarted)
        XCTAssertNil(restored.file.reader); XCTAssertTrue(restored.needsGroupSource)
        XCTAssertNil(stage.item(rightItem.id)?.file.reader, "Unlock does not reopen invisible readers")
        stage.pauseAll()
        stage.restore(restored.id)
        let revealDeadline = Date().addingTimeInterval(8)
        while stage.item(restored.id)?.image == nil, Date() < revealDeadline { try await Task.sleep(for: .milliseconds(10)) }
        let visible = try XCTUnwrap(stage.item(restored.id))
        XCTAssertNotNil(visible.file.reader); XCTAssertNotNil(visible.image)
        XCTAssertTrue(visible.displayStarted); XCTAssertTrue(visible.imagePaused, "A paused photo still renders without auto-playing")
        XCTAssertNil(stage.item(rightItem.id)?.file.reader, "Revealing one must not open a sibling")
    }

    func testAlwaysLoopSnapshotsIntoAlbumAndStartsAtA() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start()
        defer { model.stage.closeAll(); try? FileManager.default.removeItem(at: root) }
        let path = try await model.publicStore.save(Data([1]), named: "Loop.mp4", in: "Projects")
        let original = ABLoop(start: 1.25, end: 2.5)
        try await model.publicStore.setAnnotation(path, value: ItemAnnotation(alwaysLoop: original))
        let listed = try await model.publicStore.list("Projects")
        let entry = AppModel.entry(try XCTUnwrap(listed.first { $0.path == path }))
        model.createAlbum("Independent", parent: nil, adding: [entry])
        await model.playlistSave?.value
        let album = try XCTUnwrap(model.playlists.first)
        let reference = try XCTUnwrap(album.entries.first)
        XCTAssertEqual(album.style(for: reference)?.alwaysLoop, original)
        let changed = ABLoop(start: 3, end: 5)
        try await model.publicStore.updateAnnotation(path, patch: .alwaysLoop(changed))
        let queued = try await model.playlistEntries(album)
        let shortcut = try XCTUnwrap(queued.first)
        XCTAssertEqual(shortcut.annotation?.alwaysLoop, changed)
        XCTAssertEqual(shortcut.albumAlwaysLoop, original)
        let movie = try await model.open(shortcut)
        let item = MediaItem(file: movie, state: .fresh, vault: model.vault, queue: queued, playlistID: album.id)
        XCTAssertEqual(item.playback?.persistentLoop, original)
        XCTAssertEqual(item.playback?.loop, original)
        XCTAssertEqual(item.playback?.seconds, original.start)
        item.playback?.clearLoop()
        XCTAssertNil(item.playback?.persistentLoop)
        item.stop()
        XCTAssertEqual(PublicStore.annotation(at: try model.publicStore.fileURL(path))?.alwaysLoop, changed)
        let freshItems = try await model.publicStore.list("Projects")
        let fresh = AppModel.entry(try XCTUnwrap(freshItems.first { $0.path == path }))
        let originalItem = MediaItem(file: try await model.open(fresh), state: .fresh, vault: model.vault, queue: [fresh], playlistID: nil)
        XCTAssertEqual(originalItem.playback?.persistentLoop, changed)
        XCTAssertEqual(originalItem.playback?.seconds, changed.start)
        originalItem.stop()
    }

    func testDetachedAlbumCannotWriteLoopToOriginalOrAnotherWindow() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start()
        defer { model.stage.closeAll(); try? FileManager.default.removeItem(at: root) }
        let path = "Projects/Album.mp4", url = try model.publicStore.fileURL(path)
        try await WorkspaceDebugFixture.copyPreparedVideo(url)
        let original = ABLoop(start: 1, end: 2), edited = ABLoop(start: 3, end: 4)
        try await model.publicStore.setAnnotation(path, value: ItemAnnotation(alwaysLoop: original))
        let records = try await model.publicStore.list("Projects")
        let entry = AppModel.entry(try XCTUnwrap(records.first { $0.path == path }))
        model.createAlbum("Independent", parent: nil, adding: [entry]); await model.playlistSave?.value
        let album = try XCTUnwrap(model.playlists.first), ref = try XCTUnwrap(album.entries.first)
        let resolved = try await model.playlistEntries(album), presented = try XCTUnwrap(resolved.first)
        var paused = PreviewWorkspace.fresh; paused.wasPlaying = false
        let opened = try await model.open(presented)
        XCTAssertTrue(model.stage.open(opened, queue: resolved, playlist: album.id, state: paused))
        let window = try XCTUnwrap(model.stage.mainItem), player = try XCTUnwrap(window.playback)
        XCTAssertTrue(player.canPersistLoop)
        model.removeAlbumItems([ref], from: album.id)
        XCTAssertFalse(player.canPersistLoop)
        player.setLoop(edited); player.togglePersistentLoop()
        XCTAssertNil(player.persistentLoop)
        XCTAssertEqual(player.loop, edited, "Session-only A–B is still available without a writable album entry")
        model.addToAlbum([entry], id: album.id)
        XCTAssertTrue(player.canPersistLoop)
        model.removeAlbum(album.id)
        XCTAssertEqual(window.playlistID, album.id); XCTAssertFalse(player.canPersistLoop)
        // A stale callback from an open menu cannot fall through to the library route either.
        player.persistLoop?(edited)
        let orphan = PictureGroupMember(source: ref, name: entry.name, kind: "video", playlistID: album.id)
        let group = PictureGroup(name: "Saved", members: [orphan])
        let groupFile = try await model.open(entry)
        model.stage.openGroup(group, files: [orphan.id: (groupFile, [entry])], replacing: false, shelf: true)
        let restored = try XCTUnwrap(model.stage.items.values.first { $0.id != window.id })
        XCTAssertEqual(restored.playlistID, album.id)
        XCTAssertTrue(restored.file.entry.albumBound); XCTAssertFalse(try XCTUnwrap(restored.playback).canPersistLoop)
        restored.playback?.persistLoop?(edited)
        await model.playlistSave?.value
        try await settle(model)
        XCTAssertEqual(PublicStore.annotation(at: url)?.alwaysLoop, original)
    }

    func testPrivateWorkspaceKeepsMissingAlbumProvenance() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start()
        defer { model.stage.closeAll(); try? FileManager.default.removeItem(at: root) }
        try await model.openTestVault()
        let url = root.appendingPathComponent("Workspace.mp4")
        try await WorkspaceDebugFixture.copyPreparedVideo(url)
        let record = try await model.vault.importFile(url, name: "Workspace.mp4", parent: nil)
        let missing = UUID(), window = UUID()
        var paused = PreviewWorkspace.fresh; paused.wasPlaying = false
        let saved = MediaItemSnapshot(id: window, source: record.id, playback: paused, viewport: MediaViewport(), fill: false, imagePaused: true,
                                      queue: [], playlistID: missing)
        let state = MediaStageSnapshot(items: [saved], windows: [StageWindow(id: window, mode: .main, frame: StageState.defaultFrame)])
        await model.stage.restore(state) { true }
        let item = try XCTUnwrap(model.stage.item(window)), player = try XCTUnwrap(item.playback)
        XCTAssertEqual(item.playlistID, missing); XCTAssertTrue(item.file.entry.albumBound)
        XCTAssertFalse(player.canPersistLoop)
        player.persistLoop?(ABLoop(start: 1, end: 2))
        try await settle(model)
        let savedNotes = try await model.vault.itemAnnotations(for: [record.id])
        XCTAssertNil(savedNotes[record.id]?.alwaysLoop)
        model.lock(); await model.pendingLock?.value
    }

    func testAlbumFolderNavigationThumbnailInheritanceAndDragOrder() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start()
        defer { model.closePreview(); model.stage.closeAll(); try? FileManager.default.removeItem(at: root) }
        let path = "Projects/Movie.mp4", url = try model.publicStore.fileURL(path)
        try await WorkspaceDebugFixture.copyPreparedVideo(url)
        let other = try model.publicStore.fileURL("Projects/Notes.txt")
        try Data("original notes".utf8).write(to: other)
        let choice = ThumbnailChoice.still(at: 3)
        try model.publicStore.setThumbnail(path, choice: choice)
        let originals = try await model.publicStore.list("Projects").map(AppModel.entry)
        let movie = try XCTUnwrap(originals.first { $0.publicPath == path })
        let text = try XCTUnwrap(originals.first { $0.name == "Notes.txt" })
        let movieRef = try XCTUnwrap(model.albumReference(movie)), textRef = try XCTUnwrap(model.albumReference(text))
        model.createAlbum("My collection", parent: nil, adding: [movie, text])
        let id = try XCTUnwrap(model.playlists.first?.id)
        model.showAlbums(); model.navigateToAlbum(id)
        XCTAssertTrue(model.playlistLibrary); XCTAssertEqual(model.albumNavigationPath, [id])
        let sources = try await model.resolveAlbumReferences([movieRef, textRef])
        let album = try XCTUnwrap(model.playlists.first)
        let initial = try AlbumRow.build(album: album, sources: sources, matches: [], query: "")
        XCTAssertEqual(initial.first?.title, movie.name)
        XCTAssertEqual(initial.first?.image?.thumbnail, choice, "public library poster must be inherited")
        model.renameAlbumItem(movieRef, in: id, to: "My movie")
        let editedChoice = ThumbnailChoice.still(at: 8)
        model.changeAlbum(id) { $0.setStyle(AlbumShortcutStyle(source: movieRef, alias: "My movie", thumbnail: editedChoice)) }
        model.reorderAlbumItems([textRef], in: id, before: movieRef, basis: [movieRef, textRef])
        await model.playlistSave?.value
        let updated = try XCTUnwrap(model.playlists.first)
        XCTAssertEqual(updated.entries, [textRef, movieRef])
        let rows = try AlbumRow.build(album: updated, sources: sources, matches: [], query: "")
        XCTAssertEqual(rows.last?.title, "My movie")
        XCTAssertEqual(rows.last?.image?.thumbnail, editedChoice)
        XCTAssertNotEqual(rows.last?.image?.thumbnailIdentity, sources[movieRef]?.thumbnailIdentity)
        XCTAssertEqual(PublicStore.thumbnail(at: url), choice, "album edit never writes the original xattr")
        let queue = try await model.playlistEntries(updated)
        XCTAssertEqual(queue.first?.displayedName, "My movie")
        model.openAlbumEntry(try XCTUnwrap(rows.last?.playableEntry), album: updated, queue: rows.compactMap(\.playableEntry))
        try await settle(model)
        XCTAssertEqual(model.stage.mainItem?.name, "My movie")
        model.stage.closeAll()
        XCTAssertTrue(model.playlistLibrary); XCTAssertEqual(model.albumNavigationPath, [id], "closing a player returns to the same album")
        model.removeAlbumItems([movieRef], from: id); await model.playlistSave?.value
        XCTAssertEqual(model.playlists.first?.entries, [textRef])
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(PublicStore.thumbnail(at: url), choice)
        let undo = try XCTUnwrap(model.toast?.action); undo(); await model.playlistSave?.value
        XCTAssertEqual(model.playlists.first?.entries, [textRef, movieRef])
        XCTAssertEqual(model.playlists.first?.style(for: movieRef)?.thumbnail, editedChoice)
        model.closeAlbums()
        XCTAssertFalse(model.playlistLibrary); XCTAssertTrue(model.albumNavigationPath.isEmpty)
    }

    func testMixedPlaylistNavigationPersistenceAndRename() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start()
        defer { model.closePreview(); try? FileManager.default.removeItem(at: root) }
        let png = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 16)).pngData { context in UIColor.cyan.setFill(); context.fill(CGRect(x: 0, y: 0, width: 24, height: 16)) }
        for name in ["first.png", "last.png"] { let url = try model.publicStore.fileURL("Projects/" + name); try png.write(to: url) }
        let movie = try model.publicStore.fileURL("Projects/middle.mp4"); try await WorkspaceDebugFixture.copyPreparedVideo(movie)
        let items = try await model.publicStore.allFiles()
        let queue = try ["first.png", "middle.mp4", "last.png"].map { name -> ExplorerEntry in
            let item = try XCTUnwrap(items.first { $0.name == name })
            return ExplorerEntry(id: item.id, name: item.name, kind: item.kind, size: item.size, modified: item.modified, publicPath: item.path)
        }
        model.createPlaylist("Mixed collection"); try await settle(model)
        let id = try XCTUnwrap(model.playlists.first?.id)
        for item in queue { model.addToPlaylist(item, id: id); try await settle(model) }
        var list = try XCTUnwrap(model.playlists.first); list.mode = .repeatAll
        model.savePlaylists([list]); try await settle(model)
        model.playPlaylist(id); try await settle(model)
        let stage = model.stage
        XCTAssertEqual(stage.mainItem?.file.entry.name, "first.png")
        for name in ["middle.mp4", "last.png", "first.png"] {
            let item = try XCTUnwrap(stage.mainItem); stage.advance(item, direction: 1, automatic: true)
            let deadline = Date().addingTimeInterval(10)
            while stage.mainItem === item, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertEqual(stage.mainItem?.file.entry.name, name)
            XCTAssertEqual(stage.mainItem?.id, item.id, "the next item keeps the window")
        }
        stage.closeAll(); model.rename(queue[0], to: "renamed.png"); try await settle(model)
        XCTAssertEqual(model.playlists.first?.entries.first?.path, "Projects/renamed.png")
        let reloaded = AppModel.testing(root); await reloaded.start()
        XCTAssertEqual(reloaded.playlists.first?.entries.count, 3); XCTAssertEqual(reloaded.playlists.first?.mode, .repeatAll)
        XCTAssertEqual(reloaded.playlists.first?.entries.first?.path, "Projects/renamed.png")
    }
    func testFoldersOpenOnOneTapAndSequenceStillUnlocks() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start()
        defer { model.closePreview(); model.lock(); try? FileManager.default.removeItem(at: root) }
        // A single tap opens a standard folder and counts toward the sequence.
        let anchor = try XCTUnwrap(model.entries.first { $0.name == "Projects" })
        model.navigate(anchor); XCTAssertEqual(model.publicFolder, "Projects"); XCTAssertFalse(model.unlockPrompt)
        model.newFolder("Custom"); try await settle(model)
        let custom = try XCTUnwrap(model.entries.first { $0.name == "Custom" })
        model.navigate(custom); XCTAssertEqual(model.publicFolder, "Projects/Custom")
        model.up(); XCTAssertEqual(model.publicFolder, "Projects")
        model.goToBreadcrumb(-1); XCTAssertEqual(model.publicFolder, "")
        do { try await model.publicStore.delete(["Projects"]); XCTFail("Standard folders must remain fixed") } catch { }
        // The full code opens the unlock prompt and does not open the last folder.
        for name in FolderSequence.code.dropLast() { model.openStandardFolder(name) }
        XCTAssertFalse(model.unlockPrompt); XCTAssertEqual(model.publicFolder, FolderSequence.code.dropLast().last)
        model.openStandardFolder(FolderSequence.code.last!)
        XCTAssertTrue(model.unlockPrompt); XCTAssertEqual(model.publicFolder, "", "the last tap stays at the top of My Files")
        try await model.openTestVault()
        try await model.vault.createFolder(name: "Private folder", parent: nil)
        let folder = try await model.vault.list(parent: nil)[0]
        model.navigate(AppModel.entry(folder)); XCTAssertEqual(model.vaultFolder, folder.id)
    }
    func testTrashUndoAndPromptsUseTheirText() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start()
        defer { model.closePreview(); try? FileManager.default.removeItem(at: root) }
        model.openStandardFolder("Documents"); try await settle(model)
        model.prompt = .newFolder; XCTAssertEqual(model.promptText, "")
        model.promptText = "Reports"
        // An alert may clear its binding before running the action; the text must survive.
        let prompt = try XCTUnwrap(model.prompt); model.prompt = nil
        model.submitPrompt(prompt); try await settle(model)
        let folder = try XCTUnwrap(model.entries.first { $0.name == "Reports" })
        model.delete([folder]); try await settle(model)
        XCTAssertFalse(model.entries.contains { $0.name == "Reports" })
        let undo = try XCTUnwrap(model.toast?.action); undo(); try await settle(model)
        XCTAssertTrue(model.entries.contains { $0.name == "Reports" })
        model.delete([try XCTUnwrap(model.entries.first { $0.name == "Reports" })]); try await settle(model)
        model.show(.trash); try await settle(model)
        let trashed = try XCTUnwrap(model.entries.first { $0.name == "Reports" }); XCTAssertNotNil(trashed.daysLeft)
        model.deletePermanently([trashed]); try await settle(model)
        XCTAssertTrue(model.entries.isEmpty)
        XCTAssertEqual(TimeText.parse("1:05.5"), 65.5)
    }
    func testAlbumsShortcutOnlyOperationsAndPersistence() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start()
        defer { model.closePreview(); try? FileManager.default.removeItem(at: root) }
        let path = "Projects/Report.txt", original = try model.publicStore.fileURL(path)
        let bytes = Data("important file".utf8); try bytes.write(to: original)
        let entries = try await model.publicStore.list("Projects")
        let entry = AppModel.entry(try XCTUnwrap(entries.first { $0.name == "Report.txt" }))
        let ref = try XCTUnwrap(model.albumReference(entry))
        model.createAlbum("Collection", parent: nil, adding: [entry, entry])
        let first = try XCTUnwrap(model.playlists.first?.id)
        model.createAlbum("Nested", parent: first)
        let nested = try XCTUnwrap(model.playlists.last?.id)
        model.changeAlbum(first) { album in
            var appearance = AlbumAppearance(); appearance.layout = .list; appearance.liveThumbnails = false
            album.appearance = appearance
            album.setStyle(AlbumShortcutStyle(source: ref, alias: "Notes"))
        }
        model.transferAlbumShortcuts([ref], from: first, to: nested, move: false)
        model.transferAlbumShortcuts([ref], from: first, to: nested, move: true)
        await model.playlistSave?.value
        XCTAssertEqual(model.playlists.first(where: { $0.id == first })?.entries, [])
        let album = try XCTUnwrap(model.playlists.first(where: { $0.id == nested }))
        XCTAssertEqual(album.entries, [ref]); XCTAssertEqual(album.style(for: ref)?.alias, "Notes")
        let resolved = try await model.albumEntries(album); XCTAssertEqual(resolved.map(\.publicPath), [path])
        let reloaded = AppModel.testing(root); await reloaded.start()
        XCTAssertEqual(reloaded.playlists, model.playlists)
        reloaded.removeAlbum(first); await reloaded.playlistSave?.value
        XCTAssertTrue(reloaded.playlists.isEmpty); XCTAssertEqual(try Data(contentsOf: original), bytes)
    }
    func testAlbumSwapAndFindMovedOriginalWithoutMistakingReplacement() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start()
        defer { model.closePreview(); try? FileManager.default.removeItem(at: root) }
        let first = try model.publicStore.fileURL("Projects/A.txt"), second = try model.publicStore.fileURL("Projects/B.txt")
        try Data("first".utf8).write(to: first); try Data("second".utf8).write(to: second)
        let values = try await model.publicStore.list("Projects")
        let a = AppModel.entry(try XCTUnwrap(values.first { $0.name == "A.txt" }))
        let b = AppModel.entry(try XCTUnwrap(values.first { $0.name == "B.txt" }))
        let identity = try XCTUnwrap(a.publicIdentity)
        model.createAlbum("Swap", parent: nil, adding: [a, b]); await model.playlistSave?.value
        let id = try XCTUnwrap(model.playlists.first?.id)
        model.batchRename([(a, "B.txt"), (b, "A.txt")]); try await settle(model)
        let swapped = try XCTUnwrap(model.playlists.first)
        XCTAssertEqual(swapped.entries.map(\.path), ["Projects/B.txt", "Projects/A.txt"])
        XCTAssertEqual(swapped.entries.first?.identity, identity)
        let moved = try model.publicStore.fileURL("Projects/Moved.txt")
        try FileManager.default.moveItem(at: second, to: moved)
        try Data("replacement".utf8).write(to: second)
        let before = try await model.albumEntries(swapped)
        XCTAssertEqual(before.map(\.name), ["Moved.txt", "A.txt"], "A move in Files resolves on first read, without showing the replacement")
        let repaired = try await model.reconnectAlbumOriginals(id)
        XCTAssertEqual(repaired, 1)
        let after = try await model.albumEntries(try XCTUnwrap(model.playlists.first))
        XCTAssertEqual(after.map(\.name), ["Moved.txt", "A.txt"])
        XCTAssertEqual(try Data(contentsOf: moved), Data("first".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("replacement".utf8))
    }
    func testSequentialAndConcurrentMovedPiPOnlySourcesRemainResolvable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start()
        defer { try? FileManager.default.removeItem(at: root) }
        // PiP queues may refer to files not included in any album.
        var refs: [PlaylistReference] = []
        for i in 0..<4 {
            let path = try await model.publicStore.save(Data([UInt8(i)]), named: "before-\(i).mp4", in: "Projects")
            let old = try model.publicStore.fileURL(path), new = try model.publicStore.fileURL("Projects/after-\(i).mp4")
            refs.append(PlaylistReference(path: path, identity: try XCTUnwrap(PublicFileIdentity.read(old))))
            try FileManager.default.moveItem(at: old, to: new)
            try Data([99]).write(to: old)
        }
        let resolved = try await model.resolveAlbumReferences([refs[0]])
        XCTAssertEqual(resolved[refs[0]]?.name, "after-0.mp4")
        let leftRefs = [refs[1], refs[2]], rightRefs = [refs[2], refs[3]]
        async let left = model.resolveAlbumReferences(leftRefs)
        async let right = model.resolveAlbumReferences(rightRefs)
        let (a, b) = try await (left, right)
        XCTAssertEqual(leftRefs.compactMap { a[$0]?.name }, ["after-1.mp4", "after-2.mp4"])
        XCTAssertEqual(rightRefs.compactMap { b[$0]?.name }, ["after-2.mp4", "after-3.mp4"])
        XCTAssertTrue(model.playlists.isEmpty)
    }

    func testRapidAlbumEditsKeepOnlyLatestSnapshotAndFlushAtLock() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start()
        defer { model.closePreview(); model.lock(); try? FileManager.default.removeItem(at: root) }
        model.createAlbum("Initial", parent: nil)
        let id = try XCTUnwrap(model.playlists.first?.id)
        let revision = try XCTUnwrap(model.albumSourceRevisions[id])
        for n in 0..<200 { model.changeAlbum(id) { $0.name = "Public \(n)" } }
        XCTAssertEqual(model.pendingAlbumWrite?.albums.first?.name, "Public 199")
        XCTAssertEqual(model.albumSourceRevisions[id], revision, "Renaming does not re-resolve shortcuts")
        await model.playlistSave?.value
        XCTAssertNil(model.pendingAlbumWrite); XCTAssertNil(model.playlistSave)
        let saved = try await model.publicPlaylists.load()
        XCTAssertEqual(saved.first?.name, "Public 199")
        try await model.openTestVault()
        model.createAlbum("Private", parent: nil)
        let secret = try XCTUnwrap(model.playlists.first?.id)
        for n in 0..<200 { model.changeAlbum(secret) { $0.name = "Private \(n)" } }
        XCTAssertEqual(model.pendingAlbumWrite?.albums.first?.name, "Private 199")
        model.lock(); await model.pendingLock?.value
        try await model.openTestVault()
        XCTAssertEqual(model.playlists.first?.name, "Private 199")
        XCTAssertNil(model.pendingAlbumWrite); XCTAssertNil(model.playlistSave)
        model.lock(); await model.pendingLock?.value
    }

    func testThumbnailIdentityAndBoundedCacheDecoding() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "Projects/clip.mp4", url = try model.publicStore.fileURL(path)
        try Data([1, 2, 3]).write(to: url)
        let firstValues = try await model.publicStore.list("Projects")
        let first = AppModel.entry(try XCTUnwrap(firstValues.first { $0.path == path }))
        let previous = try model.publicStore.fileURL("Projects/old.mp4")
        try FileManager.default.moveItem(at: url, to: previous)
        try Data([4, 5, 6]).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: first.modified], ofItemAtPath: url.path)
        let secondValues = try await model.publicStore.list("Projects")
        let second = AppModel.entry(try XCTUnwrap(secondValues.first { $0.path == path }))
        XCTAssertNotEqual(ThumbnailLoader.sourceIdentity(first, session: model.presentationID), ThumbnailLoader.sourceIdentity(second, session: model.presentationID))
        XCTAssertNotEqual(ThumbnailLoader.key(first, session: model.presentationID), ThumbnailLoader.key(second, session: model.presentationID))
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let large = UIGraphicsImageRenderer(size: CGSize(width: 1025, height: 1025), format: format).pngData { c in UIColor.red.setFill(); c.fill(CGRect(x: 0, y: 0, width: 1025, height: 1025)) }
        XCTAssertNil(ThumbnailCodec.decode(large), "A corrupt cache must not decode an oversized surface")
        let small = UIGraphicsImageRenderer(size: CGSize(width: 128, height: 128), format: format).pngData { c in UIColor.blue.setFill(); c.fill(CGRect(x: 0, y: 0, width: 128, height: 128)) }
        XCTAssertEqual(ThumbnailCodec.decode(small)?.width, 128)
    }

    func testVideoThumbnailFramesFollowRequestedOrderAndDuplicateTimes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "Projects/sequence.mp4", url = try model.publicStore.fileURL(path)
        try await WorkspaceDebugFixture.copyPreparedVideo(url)
        let values = try await model.publicStore.list("Projects")
        let entry = AppModel.entry(try XCTUnwrap(values.first { $0.path == path }))
        let file = try await model.open(entry)
        let video = try XCTUnwrap(VideoSource(file))
        let frames = await video.frames(at: [90, 0, 90, 60], crop: nil, side: 64, exact: true)
        XCTAssertEqual(frames.count, 4)
        guard frames.count == 4 else { return }
        let a = try XCTUnwrap(frames[0].dataProvider?.data), b = try XCTUnwrap(frames[1].dataProvider?.data), c = try XCTUnwrap(frames[2].dataProvider?.data)
        XCTAssertEqual(a as Data, c as Data, "duplicate requested times use the exact same frame")
        XCTAssertNotEqual(a as Data, b as Data, "the first requested time is late, not the earliest generated frame")
    }

    func testGroupRemovalRapidEditsAndRecoveryUseCommittedMetadata() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start()
        defer { model.closePreview(); try? FileManager.default.removeItem(at: root) }
        await model.loadPictureGroups()
        let members = ["one.mp4", "two.mp4", "three.mp4"].map { name in
            PictureGroupMember(source: PlaylistReference(path: "Projects/" + name), name: name, kind: "video")
        }
        let original = PictureGroup(name: "Original", created: Date(timeIntervalSince1970: 1_700_000_000),
                                    members: members, cover: .live(member: members[1].id), synced: members.prefix(2).map(\.id))
        model.savePictureGroups([original]); await model.pictureGroupSave?.value
        for i in 0..<100 { model.changePictureGroup(original.id) { $0.name = "Group " + String(i) } }
        XCTAssertEqual(model.pendingPictureGroupWrite?.groups.first?.name, "Group 99")
        model.removePictureGroupMembers([members[1].id, members[2].id], from: original.id)
        await model.pictureGroupSave?.value
        XCTAssertNil(model.pendingPictureGroupWrite); XCTAssertNil(model.pictureGroupSave)
        let saved = try await model.publicPictureGroups.load()
        XCTAssertEqual(saved.first?.members, [members[0]])
        XCTAssertEqual(saved.first?.name, "Group 99")
        XCTAssertEqual(saved.first?.cover, .mosaic); XCTAssertEqual(saved.first?.synced, [])
        var invalid = saved; invalid[0].name = ""
        model.savePictureGroups(invalid)
        invalid[0].name = " "; model.savePictureGroups(invalid)
        await model.pictureGroupSave?.value
        XCTAssertEqual(model.pictureGroups, saved, "A failed optimistic edit must recover the actual committed list")
        XCTAssertNotNil(model.notice)
        model.removePictureGroupMembers([members[0].id], from: original.id); await model.pictureGroupSave?.value
        let final = try await model.publicPictureGroups.load()
        XCTAssertTrue(final.isEmpty)
    }

    func testVerifiedPublicEditPreservesSavedGroupQueueWithManagerOpenOrUnopened() async throws {
        for openManager in [true, false] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let model = AppModel.testing(root); await model.start()
            defer { model.closePreview(); try? FileManager.default.removeItem(at: root) }
            let path = try await model.publicStore.save(Data("first".utf8), named: "notes.txt", in: "Projects")
            let url = try model.publicStore.fileURL(path), old = try XCTUnwrap(PublicFileIdentity.read(url))
            var member = PictureGroupMember(source: PlaylistReference(path: "Projects/video.mp4"), name: "video", kind: "video")
            member.queue = [PlaylistReference(path: path, identity: old)]
            let group = PictureGroup(name: "Active", members: [member])
            try await model.publicPictureGroups.save([group])
            if openManager { await model.loadPictureGroups() }
            let identities = try await model.publicStore.writeText("second", path: path, expectedIdentity: old)
            let prior = try XCTUnwrap(identities.0), after = try XCTUnwrap(identities.1)
            XCTAssertNotEqual(prior, after)
            try await model.rebindPublicAlbumOriginal(path: path, from: prior, to: after)
            let persisted = try await model.publicPictureGroups.load()
            XCTAssertEqual(persisted.first?.members.first?.queue, [PlaylistReference(path: path, identity: after)])
            if !openManager { await model.loadPictureGroups() }
            XCTAssertEqual(model.pictureGroups, persisted)
        }
    }

    func testPrivateGroupLatestEditFlushesBeforeLockWithoutDependingOnAlbums() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start()
        defer { model.closePreview(); try? FileManager.default.removeItem(at: root) }
        try await model.openTestVault()
        model.privateAlbumSession = nil
        await model.loadPictureGroups(force: true)
        let member = PictureGroupMember(source: PlaylistReference(item: UUID()), name: "a.mp4", kind: "video")
        let group = PictureGroup(name: "Private", members: [member])
        model.savePictureGroups([group])
        for i in 0..<50 { model.changePictureGroup(group.id) { $0.name = "Private " + String(i) } }
        model.lock(); await model.pendingLock?.value
        try await model.openTestVault(); await model.loadPictureGroups(force: true)
        XCTAssertEqual(model.pictureGroups.first?.name, "Private 49")
        model.lock(); await model.pendingLock?.value
    }

    func testPrivateViewerSharesReadableBytesWithoutClosingAndRemovesOnlyItsCopy() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start()
        defer { model.closePreview(); try? FileManager.default.removeItem(at: root) }
        try await model.openTestVault()
        let payload = Data("original video bytes".utf8)
        let item = try await model.vault.importData(payload, name: "My private video.mp4", parent: nil)
        let entry = AppModel.entry(item)
        let scope = ExplorerPresentationScope.current(model)
        let opened = try await model.open(entry)
        // The viewer owns its reader; the exporter must never revoke it.
        let viewerReader = try XCTUnwrap(opened.reader)
        defer { viewerReader.revoke() }
        model.shareOpenedFile(entry, scope: scope)
        try await settle(model)
        guard case let .share(urls, _)? = model.sheet, let file = urls.first else { return XCTFail("Expected readable file in activity sheet") }
        XCTAssertEqual(urls.count, 1)
        XCTAssertEqual(file.lastPathComponent, item.name)
        XCTAssertEqual(try Data(contentsOf: file), payload)
        let presentation = try XCTUnwrap(model.sheet?.id)
        model.finishShare(presentation: presentation)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(try viewerReader.all(limit: 1_024), payload)
        let reader = try await model.vault.reader(for: item.id)
        XCTAssertEqual(try reader.all(limit: 1_024), payload); await model.vault.release(reader)
        model.lock(); await model.pendingLock?.value
        model.shareOpenedFile(entry, scope: scope)
        XCTAssertNil(model.sheet)
    }

    private func settle(_ model: AppModel) async throws {
        // Let refreshes scheduled by navigation start before waiting on them.
        try await Task.sleep(for: .milliseconds(50))
        let deadline = Date().addingTimeInterval(10)
        while model.operations.hasActive || model.loading || model.filtering, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try await model.settled(); XCTAssertFalse(model.operations.hasActive); XCTAssertNil(model.notice)
    }
}
