import XCTest
@testable import FileManagerCore

/// Replace between the libraries: folders of one name become one, files take the place of files, nothing is lost.
final class CrossingMergeTests: XCTestCase {
    private typealias Tree = [String: String?]
    private struct Place {
        let base: URL, publicRoot: URL, vault: VaultStore, store: PublicStore
        var retire: VaultStore.CrossingRetire { { [store] path, id in try await store.moveToTrash([path], identities: [path: id]) } }
    }
    private func place() async throws -> Place {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("Merge-" + UUID().uuidString, isDirectory: true)
        let publicRoot = base.appendingPathComponent("Public", isDirectory: true)
        try FileManager.default.createDirectory(at: publicRoot, withIntermediateDirectories: true)
        let vault = VaultStore(root: base.appendingPathComponent("Private"), keys: MemoryDeviceKeyStore(), transferRoot: base.appendingPathComponent("Transfers"))
        try await vault.setup(passcode: "2468")
        return Place(base: base, publicRoot: publicRoot, vault: vault, store: PublicStore(root: publicRoot, trash: base.appendingPathComponent("Trash")))
    }
    /// Paths to contents; a folder has none.
    private func write(_ tree: Tree, in root: URL) throws {
        for (path, text) in tree.sorted(by: { $0.key < $1.key }) {
            let url = root.appendingPathComponent(path)
            if let text { try Data(text.utf8).write(to: url) } else { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        }
    }
    private func write(_ tree: Tree, in vault: VaultStore) async throws {
        var folders: [String: UUID] = [:]
        for (path, text) in tree.sorted(by: { $0.key < $1.key }) {
            let parent = folders[PublicPath.parent(of: path)], name = (path as NSString).lastPathComponent
            if let text { try await vault.importData(Data(text.utf8), name: name, parent: parent) } else { folders[path] = try await vault.createFolder(name: name, parent: parent).id }
        }
    }
    private func read(_ root: URL) throws -> Tree {
        var tree: Tree = [:]
        func visit(_ url: URL, _ path: String) throws {
            for name in try FileManager.default.contentsOfDirectory(atPath: url.path) where !name.hasPrefix(".") {
                let child = url.appendingPathComponent(name), place = PublicPath.join(path, name)
                if (try? FileSystemSupport.requireDirectory(child)) != nil { tree.updateValue(nil, forKey: place); try visit(child, place) }
                else { tree[place] = String(decoding: try Data(contentsOf: child), as: UTF8.self) }
            }
        }
        try visit(root, "")
        return tree
    }
    private func read(_ vault: VaultStore) async throws -> Tree {
        var tree: Tree = [:], open: [(UUID?, String)] = [(nil, "")]
        while let (folder, path) = open.popLast() {
            for item in try await vault.list(parent: folder) {
                let place = PublicPath.join(path, item.name)
                if item.folder { tree.updateValue(nil, forKey: place); open.append((item.id, place)) }
                else { let reader = try await vault.reader(for: item.id); tree[place] = String(decoding: try reader.all(), as: UTF8.self); await vault.release(reader) }
            }
        }
        return tree
    }
    private let source: Tree = ["A": nil, "A/same.txt": "new", "A/only.txt": "only new", "A/Sub": nil, "A/Sub/x.txt": "new x", "A/Sub/Deep": nil, "A/Sub/Deep/y.txt": "y", "A/Empty": nil, "A/mix": "a file"]
    private let target: Tree = ["A": nil, "A/same.txt": "old", "A/kept.txt": "kept", "A/Sub": nil, "A/Sub/x.txt": "old x", "A/Sub/z.txt": "z", "A/mix": nil, "A/mix/in.txt": "in"]
    private let merged: Tree = ["A": nil, "A/same.txt": "new", "A/only.txt": "only new", "A/kept.txt": "kept", "A/Sub": nil, "A/Sub/x.txt": "new x", "A/Sub/z.txt": "z", "A/Sub/Deep": nil, "A/Sub/Deep/y.txt": "y",
                                "A/Empty": nil, "A/mix": nil, "A/mix/in.txt": "in", "A/mix (1)": "a file"]

    func testPublicFolderBecomesOneWithThePrivateFolderOfItsName() async throws {
        for copy in [true, false] {
            let place = try await place()
            defer { try? FileManager.default.removeItem(at: place.base) }
            try write(source, in: place.publicRoot); try await write(target, in: place.vault)
            let before = try await place.vault.list(parent: nil)
            let id = try await place.vault.planIntoVault(["A"], publicRoot: place.publicRoot, parent: nil, copy: copy, destination: "Private", merging: true)
            let result = try await place.vault.runCrossing(id, publicRoot: place.publicRoot)
            XCTAssertEqual(result.failures.map(\.message), [])
            let there = try await read(place.vault)
            XCTAssertEqual(there, merged)
            let after = try await place.vault.list(parent: nil)
            XCTAssertEqual(after.map(\.id), before.map(\.id), "the folder that was there stays the same folder")
            let trashed = try await place.vault.trashedItems()
            XCTAssertEqual(trashed.map(\.name).sorted(), ["same.txt", "x.txt"])
            XCTAssertEqual(result.displaced.count, 2)
            XCTAssertEqual(try read(place.publicRoot), copy ? source : [:])
            // Undo takes back exactly what came, then returns what was replaced.
            let session = try await place.vault.metadataSession()
            _ = try await place.vault.undoAdded(result.added, session: session)
            _ = try await place.vault.undoTrashed(result.displaced, session: session)
            let undone = try await read(place.vault)
            XCTAssertEqual(undone, target)
        }
    }
    func testPrivateFolderBecomesOneWithThePublicFolderOfItsName() async throws {
        for copy in [true, false] {
            let place = try await place()
            defer { try? FileManager.default.removeItem(at: place.base) }
            try write(target, in: place.publicRoot); try await write(source, in: place.vault)
            let folder = try await place.vault.list(parent: nil)[0]
            let id = try await place.vault.planIntoPublic([folder.id], folder: "", copy: copy, destination: "Public", mergingIn: place.publicRoot)
            let result = try await place.vault.runCrossing(id, publicRoot: place.publicRoot, progress: { _ in }, retire: place.retire)
            XCTAssertEqual(result.failures.map(\.message), [])
            XCTAssertEqual(try read(place.publicRoot), merged)
            let trashed = try await place.store.trashedItems()
            XCTAssertEqual(trashed.map(\.originalPath).sorted(), ["A/Sub/x.txt", "A/same.txt"])
            let left = try await read(place.vault)
            XCTAssertEqual(left, copy ? source : [:])
        }
    }
    func testPausedPublicMergeRejectsReplacedParentEvenWhenChildIsGenuine() async throws {
        let fm = FileManager.default
        for copy in [true, false] {
            let place = try await place()
            defer { try? fm.removeItem(at: place.base) }
            let source: Tree = ["A": nil, "A/Sub": nil, "A/Sub/new.txt": "from private"]
            let old: Tree = ["A": nil, "A/Sub": nil, "A/keep.txt": "original"]
            try write(old, in: place.publicRoot); try await write(source, in: place.vault)
            let selected = try await place.vault.list(parent: nil)[0]
            let id = try await place.vault.planIntoPublic([selected.id], folder: "", copy: copy, destination: "Public", mergingIn: place.publicRoot)
            // The decrypted file is ready; its destination was journaled, but the rename hasn't happened.
            do {
                _ = try await place.vault.runCrossing(id, publicRoot: place.publicRoot, progress: { _ in }, retire: place.retire, fault: {
                    if $0 == "rename" { throw SimulatedCrash() }
                })
                XCTFail("The test did not reach the publication checkpoint")
            } catch is SimulatedCrash {}
            let a = place.publicRoot.appendingPathComponent("A"), parked = place.base.appendingPathComponent("Parked")
            try fm.moveItem(at: a, to: parked)
            try write(["A": nil, "A/unrelated.txt": "untouched"], in: place.publicRoot)
            // Even the immediate output directory now has its old identity at its old path.
            try fm.moveItem(at: parked.appendingPathComponent("Sub"), to: a.appendingPathComponent("Sub"))
            do {
                _ = try await place.vault.runCrossing(id, publicRoot: place.publicRoot, progress: { _ in }, retire: place.retire)
                XCTFail("A namesake parent was adopted")
            } catch CrossingRecoveryError.publicMergeChanged {}
            let left = try await read(place.vault), pending = await place.vault.crossings()
            XCTAssertEqual(left, source); XCTAssertEqual(pending.map(\.id), [id])
            XCTAssertEqual(try read(place.publicRoot), ["A": nil, "A/Sub": nil, "A/unrelated.txt": "untouched"])
            try fm.moveItem(at: a.appendingPathComponent("Sub"), to: parked.appendingPathComponent("Sub"))
            try fm.moveItem(at: a, to: place.base.appendingPathComponent("Other"))
            try fm.moveItem(at: parked, to: a)
            let result = try await place.vault.runCrossing(id, publicRoot: place.publicRoot, progress: { _ in }, retire: place.retire)
            XCTAssertTrue(result.failures.isEmpty)
            XCTAssertEqual(try read(place.publicRoot), old.merging(source) { _, new in new })
            let remaining = try await read(place.vault)
            XCTAssertEqual(remaining, copy ? source : [:])
        }
    }

    func testPublicMergeRechecksFolderBeforeRetiringPrivateOriginal() async throws {
        let fm = FileManager.default, place = try await place()
        defer { try? fm.removeItem(at: place.base) }
        let source: Tree = ["A": nil, "A/Sub": nil, "A/Sub/payload.txt": "important"]
        try write(["A": nil, "A/Sub": nil, "A/keep.txt": "original"], in: place.publicRoot)
        try await write(source, in: place.vault)
        let a = place.publicRoot.appendingPathComponent("A"), parked = place.base.appendingPathComponent("Parked")
        let selected = try await place.vault.list(parent: nil)[0]
        let id = try await place.vault.planIntoPublic([selected.id], folder: "", copy: false, destination: "Public", mergingIn: place.publicRoot)
        do {
            _ = try await place.vault.runCrossing(id, publicRoot: place.publicRoot, progress: { _ in }, retire: place.retire, fault: { point in
                guard point == "removeVault" else { return }
                let fm = FileManager.default
                try fm.moveItem(at: a, to: parked)
                try fm.createDirectory(at: a, withIntermediateDirectories: false)
                // Keep the genuine subfolder and payload at the old path without renaming the file.
                try fm.moveItem(at: parked.appendingPathComponent("Sub"), to: a.appendingPathComponent("Sub"))
            })
            XCTFail("The private source was retired against an unrelated folder")
        } catch CrossingRecoveryError.publicMergeChanged {}
        let left = try await read(place.vault), pending = await place.vault.crossings()
        XCTAssertEqual(left, source); XCTAssertEqual(pending.map(\.id), [id])
        XCTAssertEqual(try read(parked), ["keep.txt": "original"])
    }

    func testWithoutReplaceBothFoldersStay() async throws {
        let place = try await place()
        defer { try? FileManager.default.removeItem(at: place.base) }
        try write(source, in: place.publicRoot); try await write(target, in: place.vault)
        let id = try await place.vault.planIntoVault(["A"], publicRoot: place.publicRoot, parent: nil, copy: true, destination: "Private")
        _ = try await place.vault.runCrossing(id, publicRoot: place.publicRoot)
        let there = try await place.vault.list(parent: nil), trashed = try await place.vault.trashedItems()
        XCTAssertEqual(there.map(\.name).sorted(), ["A", "A (1)"]); XCTAssertTrue(trashed.isEmpty)
    }
    func testFolderDeletedDuringTheMergeStopsItAndCancelKeepsWhatArrived() async throws {
        let place = try await place()
        defer { try? FileManager.default.removeItem(at: place.base) }
        try write(source, in: place.publicRoot); try await write(target, in: place.vault)
        let id = try await place.vault.planIntoVault(["A"], publicRoot: place.publicRoot, parent: nil, copy: false, destination: "Private", merging: true)
        let folder = try await place.vault.list(parent: nil)[0]
        try await place.vault.moveToTrash([folder.id])
        do { _ = try await place.vault.runCrossing(id, publicRoot: place.publicRoot); XCTFail("It went into a deleted folder") } catch is FMError {}
        XCTAssertEqual(try read(place.publicRoot), source, "nothing left its place")
        try await place.vault.cancelCrossing(id, publicRoot: place.publicRoot)
        let open = await place.vault.crossings()
        XCTAssertTrue(open.isEmpty); XCTAssertEqual(try read(place.publicRoot), source)
    }

    /// Random trees, stopped at random steps with a lock in between, must end as if nothing had happened.
    func testRandomMergesSurviveInterruptions() async throws {
        var random = CrossingRandom(state: 20_261_229)
        func tree(_ label: String) -> Tree {
            var tree: Tree = ["A": nil], folders = ["A"]
            for _ in 0..<Int.random(in: 0...5, using: &random) {
                let path = folders.randomElement(using: &random)! + "/d\(Int.random(in: 0...2, using: &random))"
                if tree.updateValue(nil, forKey: path) == nil { folders.append(path) }
            }
            for _ in 0..<Int.random(in: 0...14, using: &random) {
                let path = folders.randomElement(using: &random)! + "/f\(Int.random(in: 0...5, using: &random)).txt"
                tree[path] = label + path + String(repeating: "x", count: Int.random(in: 0...3_000, using: &random))
            }
            return tree
        }
        for round in 0..<24 {
            let coming = tree("new "), there = tree("old "), copy = round.isMultiple(of: 2), into = round % 4 < 2
            let expected = there.merging(coming) { _, new in new }, replaced = there.filter { $0.value != nil && coming[$0.key] != nil }
            let place = try await place()
            defer { try? FileManager.default.removeItem(at: place.base) }
            let id: UUID
            if into {
                try write(coming, in: place.publicRoot); try await write(there, in: place.vault)
                id = try await place.vault.planIntoVault(["A"], publicRoot: place.publicRoot, parent: nil, copy: copy, destination: "D", merging: true)
            } else {
                try write(there, in: place.publicRoot); try await write(coming, in: place.vault)
                id = try await place.vault.planIntoPublic([place.vault.list(parent: nil)[0].id], folder: "", copy: copy, destination: "D", mergingIn: place.publicRoot)
            }
            var stops = Int.random(in: 0...4, using: &random), failures: [String] = []
            while true {
                let counter = Countdown(stops > 0 ? Int.random(in: 1...12, using: &random) : .max)
                stops -= 1
                do {
                    failures = try await place.vault.runCrossing(id, publicRoot: place.publicRoot, progress: { _ in }, retire: place.retire, fault: { _ in try counter.hit() }).failures.map(\.message)
                    break
                } catch is SimulatedCrash { await place.vault.lock(); try await place.vault.unlock(passcode: "2468") }
            }
            let publicTree = try read(place.publicRoot), privateTree = try await read(place.vault)
            XCTAssertEqual(into ? privateTree : publicTree, expected, "round \(round)"); XCTAssertEqual(failures, [], "round \(round)")
            XCTAssertEqual(into ? publicTree : privateTree, copy ? coming : [:], "round \(round)")
            let trashed = into ? try await place.vault.trashedItems().count : try await place.store.trashedItems().count
            XCTAssertEqual(trashed, replaced.count, "round \(round)")
        }
    }
    private final class Countdown: @unchecked Sendable {
        private let lock = NSLock(); private var left: Int
        init(_ left: Int) { self.left = left }
        func hit() throws { if lock.withLock({ left -= 1; return left == 0 }) { throw SimulatedCrash() } }
    }

    // MARK: Imports

    func testImportUndoUsesCommittedRecordsAcrossPause() async throws {
        let place = try await place()
        defer { try? FileManager.default.removeItem(at: place.base) }
        let source: Tree = ["Folder": nil, "Folder/edited.txt": "before", "untouched.txt": "keep undo"]
        try write(source, in: place.publicRoot)
        let paths = ["Folder", "untouched.txt"]
        let origin = CrossingOrigin(root: place.publicRoot.path, paths: paths, bookmarks: [])
        let id = try await place.vault.planIntoVault(paths, publicRoot: place.publicRoot, parent: nil, copy: true, destination: "Private", origin: origin)
        do {
            _ = try await place.vault.runCrossing(id, publicRoot: place.publicRoot, progress: { _ in }, fault: {
                if $0 == "finish" { throw SimulatedCrash() }
            })
            XCTFail("The journal was removed before the planned interruption")
        } catch is SimulatedCrash {}
        let top = try await place.vault.list(parent: nil)
        let folder = try XCTUnwrap(top.first { $0.folder })
        let children = try await place.vault.list(parent: folder.id)
        let edited = try XCTUnwrap(children.first { $0.name == "edited.txt" })
        try await place.vault.saveText(edited.id, text: "another window saved this")
        let result = try await place.vault.runCrossing(id, publicRoot: place.publicRoot)
        let session = try await place.vault.metadataSession()
        XCTAssertEqual(Set(result.added.map { $0.item.name }), ["Folder", "untouched.txt"])
        do {
            _ = try await place.vault.undoAdded(result.added, session: session)
            XCTFail("Undo of the import adopted an edited child")
        } catch FMError.conflict {}
        let stillVisible = try await read(place.vault)
        XCTAssertEqual(stillVisible, source.merging(["Folder/edited.txt": "another window saved this"]) { _, new in new })
        // The existing "leave out what changed" retry still reverses an independent untouched root.
        let undone = try await place.vault.undoUnchanged(result.added, deleted: false, session: session)
        XCTAssertEqual(undone.map { $0.item.name }, ["untouched.txt"])
        let remaining = try await read(place.vault)
        XCTAssertEqual(remaining, ["Folder": nil, "Folder/edited.txt": "another window saved this"])
    }

    func testImportUndoAfterUnlockDoesNotAdoptOlderRoots() async throws {
        let place = try await place()
        defer { try? FileManager.default.removeItem(at: place.base) }
        // A folder spanning two ordinary crossing batches, followed by an independent fresh root.
        var coming: Tree = ["Folder": nil, "later.txt": "later"]
        for i in 0...32 { coming["Folder/part-\(i).txt"] = "part \(i)" }
        try write(coming, in: place.publicRoot)
        let paths = ["Folder", "later.txt"]
        let origin = CrossingOrigin(root: place.publicRoot.path, paths: paths, bookmarks: [])
        let id = try await place.vault.planIntoVault(paths, publicRoot: place.publicRoot, parent: nil, copy: true, destination: "Private", origin: origin)
        do {
            _ = try await place.vault.runCrossing(id, publicRoot: place.publicRoot, progress: { _ in }, fault: {
                if $0 == "committed" { throw SimulatedCrash() }
            })
            XCTFail("The first publication should interrupt the crossing")
        } catch is SimulatedCrash {}
        let first = try await read(place.vault)
        XCTAssertEqual(first.count, 33)
        XCTAssertFalse(first.keys.contains("later.txt"))
        await place.vault.lock()
        try await place.vault.unlock(passcode: "2468")
        let result = try await place.vault.runCrossing(id, publicRoot: place.publicRoot)
        let all = try await read(place.vault)
        XCTAssertEqual(all, coming, "the import still resumes, even though earlier Undo evidence expired at lock")
        XCTAssertEqual(result.added.map { $0.item.name }, ["later.txt"])
        let session = try await place.vault.metadataSession()
        let undone = try await place.vault.undoAdded(result.added, session: session)
        XCTAssertEqual(undone.count, 1)
        coming.removeValue(forKey: "later.txt")
        let remaining = try await read(place.vault)
        XCTAssertEqual(remaining, coming, "Undo must not adopt the previously published folder or a subset of it")
    }

    func testImportUndoDoesNotClaimIndependentlyTrashedConflict() async throws {
        let place = try await place()
        defer { try? FileManager.default.removeItem(at: place.base) }
        try await write(["same.txt": "original"], in: place.vault)
        try write(["same.txt": "incoming"], in: place.publicRoot)
        let objects = try await place.vault.list(parent: nil)
        let original = try XCTUnwrap(objects.first)
        let origin = CrossingOrigin(root: place.publicRoot.path, paths: ["same.txt"], bookmarks: [])
        let id = try await place.vault.planIntoVault(origin.paths, publicRoot: place.publicRoot, parent: nil, copy: true,
                                                    destination: "Private", merging: true, origin: origin)
        // It was a conflict when the plan was built, but another window removes it first.
        try await place.vault.moveToTrash([original.id])
        let result = try await place.vault.runCrossing(id, publicRoot: place.publicRoot)
        XCTAssertTrue(result.displaced.isEmpty)
        XCTAssertEqual(result.added.count, 1)
        let session = try await place.vault.metadataSession()
        _ = try await place.vault.undoAdded(result.added, session: session)
        _ = try await place.vault.undoTrashed(result.displaced, session: session)
        let remaining = try await read(place.vault), trash = try await place.vault.trashedItems()
        XCTAssertTrue(remaining.isEmpty)
        XCTAssertTrue(trash.contains { $0.id == original.id }, "the independently deleted original stays in Recently Deleted")
    }

    func testImportFromOutsideKeepsHiddenFilesLeavesLeftoversAndResumes() async throws {
        let place = try await place()
        defer { try? FileManager.default.removeItem(at: place.base) }
        let outside = place.base.appendingPathComponent("Drive")
        try write(["Drive": nil], in: place.base)
        try write(["One": nil, "One/a.txt": "a", "One/.hidden": "h", "One/.DS_Store": "s", "One/._a.txt": "s", "b.txt": "b"], in: outside)
        let urls = ["One", "b.txt"].map { outside.appendingPathComponent($0) }
        let common = try XCTUnwrap(CrossingOrigin.common(urls))
        XCTAssertEqual(common.paths, ["One", "b.txt"])
        let origin = CrossingOrigin(root: common.root.path, paths: common.paths, bookmarks: [])
        let id = try await place.vault.planIntoVault(common.paths, publicRoot: common.root, parent: nil, copy: true, destination: "Private", origin: origin)
        let counter = Countdown(2)
        do { _ = try await place.vault.runCrossing(id, publicRoot: common.root, progress: { _ in }, fault: { _ in try counter.hit() }) } catch is SimulatedCrash {}
        await place.vault.lock(); try await place.vault.unlock(passcode: "2468")
        let listed = await place.vault.crossings(), kept = try await place.vault.crossingOrigin(id)
        XCTAssertEqual(listed.map(\.imported), [true]); XCTAssertEqual(kept, origin)
        let result = try await place.vault.runCrossing(id, publicRoot: common.root)
        XCTAssertEqual(result.failures.map(\.message), [])
        let there = try await read(place.vault)
        XCTAssertEqual(there, ["One": nil, "One/a.txt": "a", "One/.hidden": "h", "b.txt": "b"])
        XCTAssertEqual(result.added.count, 2)
    }
    func testAnImportWhoseSourceIsGoneCanBeCancelledAndKeepsWhatArrived() async throws {
        let place = try await place()
        defer { try? FileManager.default.removeItem(at: place.base) }
        let outside = place.base.appendingPathComponent("Drive")
        try write(["Drive": nil], in: place.base); try write(["One": nil, "One/a.txt": "a"], in: outside)
        let id = try await place.vault.planIntoVault(["One"], publicRoot: outside, parent: nil, copy: true, destination: "Private", origin: CrossingOrigin(root: outside.path, paths: ["One"], bookmarks: []))
        do { _ = try await place.vault.runCrossing(id, publicRoot: outside, progress: { _ in }, fault: { if $0 == "committed" { throw SimulatedCrash() } }) } catch is SimulatedCrash {}
        try FileManager.default.removeItem(at: outside)
        try await place.vault.cancelCrossing(id, publicRoot: place.base.appendingPathComponent("Nowhere"))
        let there = try await read(place.vault), open = await place.vault.crossings()
        XCTAssertEqual(there, ["One": nil, "One/a.txt": "a"]); XCTAssertTrue(open.isEmpty)
    }
    func testCommonFolderOfSources() throws {
        func common(_ paths: [String]) -> [String]? { CrossingOrigin.common(paths.map { URL(fileURLWithPath: $0) })?.paths }
        XCTAssertEqual(common(["/x/y/a", "/x/y/b"]), ["a", "b"])
        XCTAssertEqual(common(["/x/1/a", "/x/2/b"]), ["1/a", "2/b"])
        XCTAssertEqual(common(["/x/y/a"]), ["a"])
        XCTAssertNil(common([]))
        XCTAssertEqual(CrossingOrigin.common([URL(fileURLWithPath: "/x/1/a"), URL(fileURLWithPath: "/x/2/b")])?.root.standardizedFileURL.path, URL(fileURLWithPath: "/x").standardizedFileURL.path)
    }

    // MARK: Copies that can wait

    func testPublicFolderKeepsUserDotfilesInVault() async throws {
        let place = try await place()
        defer { try? FileManager.default.removeItem(at: place.base) }
        try write(["A": nil, "A/.notes": "owner", "A/.DS_Store": "system"], in: place.publicRoot)
        let id = try await place.vault.planIntoVault(["A"], publicRoot: place.publicRoot, parent: nil, copy: true, destination: "Private")
        _ = try await place.vault.runCrossing(id, publicRoot: place.publicRoot)
        let tree = try await read(place.vault)
        XCTAssertEqual(tree, ["A": nil, "A/.notes": "owner"])
    }

    func testExclusiveCopyPreservesExistingDestination() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        try write(["from": "new", "to": "original"], in: base)
        let destination = base.appendingPathComponent("to")
        XCTAssertThrowsError(try CopyMonitor().copy(base.appendingPathComponent("from"), to: destination))
        XCTAssertEqual(try Data(contentsOf: destination), Data("original".utf8))
    }

    func testHeldCopyWaitsAndGoesOn() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("Monitor-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        try write(["In": nil, "In/a": String(repeating: "a", count: 200_000), "In/S": nil, "In/S/b": "b"], in: base)
        let bytes = Bytes(), monitor = CopyMonitor { bytes.set($0) }, from = base.appendingPathComponent("In"), to = base.appendingPathComponent("Out")
        monitor.hold(true)
        let work = Task { try await BackgroundWork.run { try monitor.copy(from, to: to) } }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(FileManager.default.fileExists(atPath: to.path))
        monitor.hold(false)
        try await work.value
        XCTAssertEqual(try read(to), try read(from)); XCTAssertEqual(CopyMonitor.size(of: from), 200_001); XCTAssertEqual(bytes.value, 200_001)
        monitor.hold(true)
        let stopped = Task { try await BackgroundWork.run { try monitor.copy(from, to: base.appendingPathComponent("No")) } }
        try await Task.sleep(for: .milliseconds(100)); stopped.cancel()
        do { try await stopped.value; XCTFail("It was cancelled") } catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: base.appendingPathComponent("No").path))
    }
    private final class Bytes: @unchecked Sendable {
        private let lock = NSLock(); private var last: Int64 = 0
        func set(_ value: Int64) { lock.withLock { last = value } }
        var value: Int64 { lock.withLock { last } }
    }
}
