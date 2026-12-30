// The public store (ordinary files) with the same interruptions as the private library, and random
// operations against a model. On a computer without Apple's file system the extended attributes and
// the file coordination are missing; everything else is the code the app runs.
import Foundation

extension VaultChecks {
    /// Every file below the library and in Recently Deleted: its path and what it holds.
    struct PublicPicture: Equatable {
        var files: [String: Data] = [:], folders = Set<String>(), trash: [String: Data] = [:]
        var contents: [Data] { (Array(files.values) + Array(trash.values)).sorted { $0.lexicographicallyPrecedes($1) } }
        static func of(_ base: URL) -> PublicPicture {
            var picture = PublicPicture()
            func walk(_ folder: URL, _ visit: (String, Bool, URL) -> Void) {
                guard let entries = FileManager.default.enumerator(atPath: folder.path) else { return }
                for case let relative as String in entries {
                    let path = PublicPath.enumerated(relative)
                    visit(path, entries.fileAttributes?[.type] as? FileAttributeType == .typeDirectory, folder.appendingPathComponent(relative))
                }
            }
            walk(base.appendingPathComponent("Documents")) { path, folder, url in if folder { picture.folders.insert(path) } else { picture.files[path] = (try? Data(contentsOf: url)) ?? Data("unreadable".utf8) } }
            walk(base.appendingPathComponent("Support/Recently Deleted")) { path, folder, url in
                // Without the random folder an item is kept in.
                let name = path.split(separator: "/").dropFirst().joined(separator: "/")
                if !folder, name != ".record", !name.isEmpty { picture.trash[name + (picture.trash[name] == nil ? "" : UUID().uuidString)] = try? Data(contentsOf: url) }
            }
            return picture
        }
    }
    struct PublicOperation {
        let name: String
        /// Nothing between the state before and the one after, as long as the app goes on running.
        var atomic = true
        /// One rename: nothing between the two after the end of the process either.
        var single = false
        let run: @Sendable (PublicStore, URL) async throws -> Void
    }
    static func publicStore(_ base: URL) -> PublicStore {
        PublicStore(root: base.appendingPathComponent("Documents", isDirectory: true), trash: base.appendingPathComponent("Support/Recently Deleted", isDirectory: true))
    }
    static func identity(_ path: String, _ base: URL) throws -> PublicFileIdentity {
        guard let id = PublicFileIdentity.read(base.appendingPathComponent("Documents/" + path)) else { throw FMError.invalidPath }
        return id
    }
    static let publicOperations: [PublicOperation] = [
        PublicOperation(name: "create folder", single: true) { store, _ in _ = try await store.createFolder("New", in: "Projects") },
        PublicOperation(name: "save", single: true) { store, _ in _ = try await store.save(Data("saved".utf8), named: "a.txt", in: "Projects") },
        PublicOperation(name: "import a file", single: true) { store, base in _ = try await store.importFile(base.appendingPathComponent("outside.bin"), in: "Projects") },
        PublicOperation(name: "import a folder", single: true) { store, base in _ = try await store.importFile(base.appendingPathComponent("Outside"), in: "") },
        PublicOperation(name: "edit", single: true) { store, _ in _ = try await store.writeText("a new text", path: "Projects/a.txt") },
        PublicOperation(name: "rename", single: true) { store, _ in _ = try await store.rename("Projects/a.txt", to: "z.txt") },
        PublicOperation(name: "swap names") { store, _ in _ = try await store.rename([("Projects/a.txt", "b.txt"), ("Projects/b.txt", "a.txt"), ("Projects/Inner", "Other")]) },
        PublicOperation(name: "move", single: true) { store, _ in _ = try await store.transfer(["Projects/Inner"], to: "Pictures", copy: false) },
        PublicOperation(name: "move several", atomic: false) { store, _ in _ = try await store.transfer(["Projects/a.txt", "Projects/b.txt"], to: "Pictures", copy: false) },
        PublicOperation(name: "copy", single: true) { store, _ in _ = try await store.transfer("Projects/a.txt", to: "Projects", copy: true) },
        PublicOperation(name: "copy a folder", single: true) { store, _ in _ = try await store.transfer("Projects/Inner", to: "Projects", copy: true) },
        PublicOperation(name: "delete several") { store, _ in _ = try await store.moveToTrash(["Projects/a.txt", "Projects/Inner", "Projects/b.txt"]) },
        PublicOperation(name: "restore") { store, _ in
            guard let item = try await store.trashedItems().first(where: { $0.name == "old.txt" }) else { throw FMError.invalidPath }
            _ = try await store.restoreFromTrash([item.id])
        },
        PublicOperation(name: "delete for good") { store, _ in try await store.emptyTrash() },
        PublicOperation(name: "replace") { store, base in
            _ = try await store.replacePublication(base.appendingPathComponent("outside.bin"), at: "Projects/a.txt", expected: identity("Projects/a.txt", base))?.displacedTrash
        },
        PublicOperation(name: "download") { store, base in
            let job = base.appendingPathComponent("Support/Job"), staged = job.appendingPathComponent("staged")
            if !FileManager.default.fileExists(atPath: job.path) {
                try FileManager.default.createDirectory(at: job, withIntermediateDirectories: true)
                try Data("downloaded".utf8).write(to: staged)
            }
            _ = try await store.publishDownload(staged: "staged", bytes: 10, named: "a.txt", in: "Projects", job: job, output: UUID(uuidString: "11111111-0000-4000-8000-000000000001")!)
        },
    ]

    static func publicStepChecks(_ base: URL, endings: [StorageSimulator.Ending], seed: UInt64) async {
        let fm = FileManager.default, started = Date()
        var random = Random(state: seed), runs = 0
        do {
            let patient = base.appendingPathComponent("patient", isDirectory: true)
            let store = publicStore(patient)
            try await store.prepare()
            for (path, text) in [("Projects/a.txt", "text a"), ("Projects/b.txt", "text b"), ("Projects/Inner/c.txt", "text c"), ("Projects/Inner/Deep/d.txt", "text d"), ("old.txt", "old text"), ("Pictures/a.txt", "other a")] {
                let url = patient.appendingPathComponent("Documents/" + path)
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(text.utf8).write(to: url)
            }
            try Data("from outside".utf8).write(to: patient.appendingPathComponent("outside.bin"))
            try fm.createDirectory(at: patient.appendingPathComponent("Outside/Sub"), withIntermediateDirectories: true)
            try Data("outside too".utf8).write(to: patient.appendingPathComponent("Outside/Sub/e.txt"))
            _ = try await store.moveToTrash(["old.txt"])
            let before = PublicPicture.of(patient)
            for operation in publicOperations {
                let calm = base.appendingPathComponent("calm", isDirectory: true)
                try fm.copyItem(at: patient, to: calm)
                let watcher = StorageSimulator(at: -1, ending: .watch, saved: base.appendingPathComponent("saved"), seed: 0)
                watcher.install()
                do { try await operation.run(publicStore(calm), calm) } catch { expect(false, "public \(operation.name): \(error)") }
                StorageSimulator.remove()
                for violation in watcher.violations { expect(false, "public " + operation.name + ": " + violation) }
                let after = PublicPicture.of(calm)
                expect(after != before, "public \(operation.name) does something")
                try fm.removeItem(at: calm)
                for ending in endings {
                    for step in 0..<watcher.steps {
                        runs += 1
                        let folder = base.appendingPathComponent("run", isDirectory: true), label = "public \(operation.name), \(ending.rawValue) at step \(step) of \(watcher.steps)"
                        try? fm.removeItem(at: folder)
                        try fm.copyItem(at: patient, to: folder)
                        let box = TaskBox()
                        let simulator = StorageSimulator(at: step, ending: ending, saved: base.appendingPathComponent("saved"), seed: random.next()) { box.cancel() }
                        simulator.install()
                        let task = Task { try await operation.run(publicStore(folder), folder) }
                        box.set(task)
                        var failure: Error?
                        do { try await task.value } catch { failure = error }
                        if ending == .power { simulator.losePower() }
                        StorageSimulator.remove()
                        // The next start.
                        let next = publicStore(folder)
                        _ = await ok(label + ": prepares") { try await next.prepare() }
                        if operation.name == "download", failure != nil {
                            _ = await ok(label + ": finishes the download") { try await operation.run(next, folder) }
                            let now = PublicPicture.of(folder)
                            expect(now.files == after.files, label + ": downloaded once, \(now.files.keys.sorted())")
                            continue
                        }
                        let now = PublicPicture.of(folder)
                        if failure == nil { expect(now == after, label + ": finished, but \(describe(now, after))") }
                        else if operation.atomic, operation.single || ending == .fullDisk || ending == .cancel {
                            expect(now == before || now == after, label + ": neither before nor after: \(describe(now, before))")
                        }
                        // Nothing anyone had is gone, unless deleting it for good was the point.
                        if operation.name != "delete for good" {
                            var left = now.contents
                            for data in before.contents where !(operation.name == "edit" && data == Data("text a".utf8)) {
                                if let index = left.firstIndex(of: data) { left.remove(at: index) } else { expect(false, label + ": lost “\(String(decoding: data, as: UTF8.self))”, \(describe(now, before))") }
                            }
                        }
                        expect(!now.files.keys.contains { $0.contains(".fm-rename-") } && !now.folders.contains { $0.contains(".fm-rename-") }, label + ": no temporary name is left")
                    }
                }
            }
        } catch { expect(false, "public step checks: \(error)") }
        StorageSimulator.remove()
        print("PUBLIC_STEP_CHECKS \(endings.map(\.rawValue).joined(separator: "+")) runs=\(runs)" + String(format: " %.1f s", Date().timeIntervalSince(started)))
    }
    private static func describe(_ now: PublicPicture, _ wanted: PublicPicture) -> String {
        func list(_ picture: PublicPicture) -> Set<String> {
            Set(picture.files.map { $0.key + "=" + String(decoding: $0.value, as: UTF8.self) } + picture.trash.map { "deleted " + $0.key + "=" + String(decoding: $0.value, as: UTF8.self) } + picture.folders.map { $0 + "/" })
        }
        let a = list(now), b = list(wanted)
        return (b.subtracting(a).sorted().map { "-" + $0 } + a.subtracting(b).sorted().map { "+" + $0 }).prefix(8).joined(separator: ", ")
    }

    /// Random operations against a model of the tree; listing, counting and searching agree with it.
    static func publicFuzz(_ base: URL, seed: UInt64, steps: Int) async {
        let fm = FileManager.default
        var random = Random(state: seed), refused = 0
        let store = publicStore(base), names = ["a.txt", "A.TXT", "b.jpg", "Caf\u{E9}", "x (1).txt", "note.md"]
        do {
            try await store.prepare()
            var model = PublicPicture.of(base), trashed: [UUID: Int] = [:], serial = 0
            for step in 0..<steps {
                let folders = model.folders.sorted(), files = model.files.keys.sorted()
                func folder() -> String { random.chance(25) ? "" : random.pick(folders) }
                func some() -> [String] { let all = files + folders.filter { !FolderSequence.anchors.contains($0) }; return all.isEmpty ? [] : (0..<random.int(1...3)).map { _ in random.pick(all) } }
                let held = model.contents.count
                var added = 0, removed = 0
                do {
                    switch random.int(0...10) {
                    case 0: _ = try await store.createFolder(random.pick(["F", "f", "G"]), in: folder(), uniquing: random.chance(50))
                    case 1, 2: serial += 1; _ = try await store.save(Data("file \(serial)".utf8), named: random.pick(names), in: folder()); added = 1
                    case 3: if let path = some().first { _ = try await store.rename(path, to: random.pick(names)) }
                    case 4:
                        // Several names in one folder, swapped or shifted.
                        let group = Dictionary(grouping: files, by: PublicPath.parent(of:)).values.filter { $0.count >= 2 }.sorted { $0[0] < $1[0] }
                        if !group.isEmpty {
                            let pick = random.pick(group), a = pick[0], b = pick[1], last = { (path: String) in (path as NSString).lastPathComponent }
                            _ = try await store.rename([(a, last(b)), (b, random.chance(70) ? last(a) : "shifted.txt")])
                        }
                    case 5: _ = try await store.transfer(some(), to: folder(), copy: false)
                    case 6:
                        let picked = PublicPath.topLevel(some())
                        added = model.files.keys.filter { path in picked.contains { path == $0 || path.hasPrefix($0 + "/") } }.count
                        if files.count + added > 80 { added = 0; continue } // Copies of copies grow without end.
                        _ = try await store.transfer(picked, to: folder(), copy: true)
                    case 7: for id in try await store.moveToTrash(some()) { trashed[id] = step }
                    case 8: if let id = trashed.keys.sorted(by: { $0.uuidString < $1.uuidString }).first { trashed[id] = nil; _ = try await store.restoreFromTrash([id]) }
                    case 9: if random.chance(20) { removed = model.trash.count; trashed = [:]; try await store.emptyTrash() }
                    default:
                        if let path = files.randomElement(using: &random) {
                            let outside = base.appendingPathComponent("incoming"); serial += 1
                            try Data("file \(serial)".utf8).write(to: outside)
                            _ = try await store.replacePublication(outside, at: path, expected: identity(path, base))?.displacedTrash; added = 1
                            for item in try await store.trashedItems() where trashed[item.id] == nil { trashed[item.id] = step }
                        }
                    }
                } catch { refused += 1; added = -1 }
                let now = PublicPicture.of(base)
                if added >= 0 { expect(now.contents.count == held + added - removed, "public step \(step): \(now.contents.count) files, expected \(held + added - removed)") }
                else { expect(now.contents.count >= held, "public step \(step): a refused change lost a file") }
                model = now
                if step % 20 == 0 {
                    let all = try await store.allFiles()
                    expect(Set(all.map(\.path)) == Set(now.files.keys), "public step \(step): allFiles agrees with the disk")
                    for path in [""] + now.folders.sorted().prefix(4) {
                        let listed = try await store.list(path)
                        let expected = Set((now.files.keys.map { $0 } + now.folders).filter { PublicPath.parent(of: $0) == path })
                        expect(Set(listed.map(\.path)) == expected, "public step \(step): list of '\(path)'")
                        for entry in listed where entry.folder { expect(entry.childCount == (now.files.keys.map { $0 } + now.folders).filter { PublicPath.parent(of: $0) == entry.path }.count, "public step \(step): count of \(entry.path)") }
                    }
                    let found = try await store.search("a")
                    expect(Set(found.map(\.path)) == Set((now.files.keys.map { $0 } + now.folders).filter { ($0 as NSString).lastPathComponent.localizedStandardContains("a") }), "public step \(step): search")
                    let deleted = try await store.trashedItems().count, counted = await store.trashedCount()
                    expect(deleted == counted, "public step \(step): trash count")
                }
            }
        } catch { expect(false, "public fuzz: \(error)") }
        try? fm.removeItem(at: base)
        print("PUBLIC_FUZZ steps=\(steps) refused=\(refused)")
    }
}
