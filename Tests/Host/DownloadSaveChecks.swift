import Foundation

private func section(_ name: String, _ body: @MainActor (Bench) async throws -> Void) async {
    if let only = ProcessInfo.processInfo.environment["FM_SECTION"], !name.contains(only) { return }
    let start = RateLimiter.clock()
    do { let bench = try await Bench(); try await body(bench); for run in await bench.center.running.values { run.task.cancel() } }
    catch { expect(false, "\(name): \(error)") }
    StorageFaults.hook = nil
    note(String(format: "  saving: \(name) %.2f s", RateLimiter.clock() - start))
}

/// What a private download left in the library, by the name it was asked for.
private struct Wanted { var id: UUID, size: Int, seed: Int }

extension Bench {
    var incoming: URL { root.appendingPathComponent("Private/Incoming") }
    var sealed: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: incoming.path)) ?? []).sorted() }
    fileprivate func settled(_ all: [Wanted]) async throws { for one in all where item(one.id) != nil { try await done(one.id) } }
    /// Every file is there once, whole; nothing is left behind.
    fileprivate func complete(_ all: [Wanted], _ what: String) async throws {
        for one in all {
            // Finished before a lock: its row went with the lock.
            guard item(one.id) == nil || item(one.id)?.state == .completed else { expect(false, "\(what): \(String(describing: item(one.id)?.state)) \(item(one.id)?.detail ?? "")"); continue }
            let reader = try await vault.reader(for: one.id)
            expect(try reader.all(limit: one.size + 10) == Server.bytes(one.size, seed: one.seed), "\(what): bytes of \(item(one.id)?.name ?? "")")
            await vault.release(reader)
        }
        await center.writer.flush()
        let ids = Set(all.map(\.id)), left = sealed.filter { name in ids.contains { name.hasPrefix($0.uuidString.lowercased()) } }
        expect(left.isEmpty, "\(what): left \(left)")
    }
    fileprivate func add(_ count: Int, seed: Int, _ more: (Int) -> String) -> [Wanted] {
        let mega = 1 << 20, sizes = [900, 70_000, mega, 3 * mega + 5, mega + 1]
        return (0..<count).compactMap { index in
            let size = sizes[index % sizes.count], request = DownloadRequest(url: Server.file(UUID().uuidString, size, seed: seed + index, "name=f\(seed)-\(index).bin" + more(index)), privately: true)
            return center.enqueue(request).map { Wanted(id: $0, size: size, seed: seed + index) }
        }
    }
    /// Another part of the system changes something about the sealed records, not their contents.
    nonisolated static func names(_ folder: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }
    nonisolated static func touch(_ folder: URL, _ suffix: String = ".state") {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasSuffix(suffix) {
            try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -Double.random(in: 1...9_000))], ofItemAtPath: folder.appendingPathComponent(name).path)
        }
    }
}

func savingChecks() async throws {
    let mega = 1 << 20
    func key() -> String { UUID().uuidString }
    await section("private, one after the other and many at once") { bench in
        let center = bench.center, vault = bench.vault
        center.change { $0.activeDownloads = 10 }
        try await vault.setup(passcode: "2468"); await center.openPrivate()
        var all: [Wanted] = []
        for round in 0..<4 {
            let one = bench.add(1, seed: 100 + round) { _ in "" }; try await bench.done(one[0].id); all += one
        }
        try await bench.complete(all, "one after the other")
        for round in 0..<4 {
            all = bench.add(20, seed: 200 + 20 * round) { $0 % 3 == 0 ? "&rate=2000000" : $0 % 3 == 1 ? "&ranges=0" : "" }
            // Locked and opened again while they run.
            if round > 0 {
                try await Task.sleep(for: .milliseconds(60 * round))
                await center.closePrivate(); await vault.lock(); try await vault.unlock(passcode: "2468"); await center.openPrivate()
            }
            try await bench.settled(all)
            try await bench.complete(all, "round \(round)")
        }
        await center.closePrivate(); await vault.lock()
    }

    await section("private records touched from outside") { bench in
        let center = bench.center, vault = bench.vault, incoming = bench.incoming
        center.change { $0.activeDownloads = 8 }
        try await vault.setup(passcode: "2468"); await center.openPrivate()
        let toucher = Task.detached { while !Task.isCancelled { Bench.touch(incoming); try? await Task.sleep(for: .milliseconds(15)) } }
        defer { toucher.cancel() }
        let all = bench.add(16, seed: 400) { _ in "&rate=4000000" }
        for one in all { try await bench.done(one.id) }
        try await bench.complete(all, "touched")
        // The same across a lock, with the plan pages of streams.
        let second = bench.add(6, seed: 440) { _ in "&rate=2000000" }
        let stream = try XCTUnwrap(center.enqueue(DownloadRequest(url: Server.hls("a10/master/master.m3u8", "token=1&rate=200000"), title: "Touched", kind: .stream, mediaIntent: true, privately: true)))
        let pages = Task.detached { while !Task.isCancelled { for name in Bench.names(incoming) where name.split(separator: ".").last?.count == 65 { Bench.touch(incoming, name) }; try? await Task.sleep(for: .milliseconds(15)) } }
        defer { pages.cancel() }
        try await Task.sleep(for: .milliseconds(300))
        await center.closePrivate(); await vault.lock(); try await vault.unlock(passcode: "2468"); await center.openPrivate()
        try await bench.settled(second)
        try await bench.done(stream); expect(bench.item(stream)?.state == .completed, "Stream: \(String(describing: bench.item(stream)))")
        try await bench.complete(second, "touched across a lock")
        await center.closePrivate(); await vault.lock()
    }

    await section("private records that cannot be written") { bench in
        let center = bench.center, vault = bench.vault
        try await vault.setup(passcode: "2468"); await center.openPrivate()
        @MainActor func run(_ what: String, seed: Int, issue: Bool, _ hook: @escaping @Sendable (StorageStep) throws -> Void) async throws {
            StorageFaults.hook = hook
            let all = bench.add(5, seed: seed) { _ in "&rate=9000000" }
            for one in all { try await bench.done(one.id) }
            let issues = all.compactMap { bench.item($0.id)?.recordIssue }
            expect(!issue || !issues.isEmpty && issues.allSatisfy { $0.contains("28") || $0.contains("5") }, "\(what): the reason is kept: \(issues)")
            StorageFaults.hook = nil
            try await bench.complete(all, what)
        }
        let full = POSIXError(.ENOSPC), broken = POSIXError(.EIO)
        @Sendable func isState(_ url: URL) -> Bool { url.pathExtension == "state" }
        let once = Box(Set<String>())
        try await run("failed once", seed: 500, issue: true) { step in
            if case .rename(_, let to) = step, isState(to), !once.value.contains(to.path) { once.value.insert(to.path); throw full }
        }
        try await run("failed every time", seed: 510, issue: true) { step in if case .rename(_, let to) = step, isState(to) { throw full } }
        let flushes = Box(0)
        try await run("failed after the rename", seed: 520, issue: true) { step in
            if case .synchronizeDirectory(let folder) = step, folder.lastPathComponent == "Incoming", flushes.value < 12 { flushes.value += 1; throw broken }
        }
        // Nobody knows when the system empties a temporary folder.
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("FileManagerTransactions"), wiped = Box(0)
        try await run("staging folder gone", seed: 530, issue: false) { step in
            if case .write(let file) = step, file.deletingLastPathComponent().lastPathComponent == staging.lastPathComponent, wiped.value < 40 { wiped.value += 1; try? FileManager.default.removeItem(at: staging) }
        }
        expect(wiped.value > 5, "The folder was gone \(wiped.value) times")
        // It is written by itself a moment later, without anything else happening.
        let failing = Box(true)
        StorageFaults.hook = { step in if failing.value, case .rename(_, let to) = step, isState(to) { throw full } }
        let slow = try XCTUnwrap(center.enqueue(DownloadRequest(url: Server.file(key(), 30 << 20, "rate=200000&name=slow.bin"), privately: true)))
        try await bench.until("told", 10) { bench.item(slow)?.recordPending == true }
        failing.value = false
        try await bench.until("written by itself", 10) { bench.item(slow)?.recordPending == false }
        expect(bench.sealed.contains(slow.uuidString.lowercased() + ".state"), "Its record is there")
        center.remove(slow); StorageFaults.hook = nil
        await center.closePrivate(); await vault.lock()
    }

    await section("stuck with the old error") { bench in
        let center = bench.center, vault = bench.vault, size = 5 * mega + 3
        try await vault.setup(passcode: "2468"); await center.openPrivate()
        for (index, byLink) in [false, true].enumerated() {
            // All bytes are there, the record says what the former version wrote (a wrong checksum stops it at the same place).
            let place = key(), url = Server.file(place, size, seed: 60 + index, "name=stuck\(index).bin")
            let id = try XCTUnwrap(center.enqueue(DownloadRequest(url: url, privately: true, checksum: ChecksumClaim(String(repeating: "0", count: 64)))))
            try await bench.done(id); expect(bench.item(id)?.wrongSum == true, "Stopped before saving")
            var record = try XCTUnwrap(center.records[id])
            await center.writer.flush()
            await center.closePrivate()
            record.checksum = nil; record.file?.checksum = nil; record.failure = "The download checkpoint could not be saved. Its partial data was kept; resume to retry."
            try await vault.saveTransferState(id, try RecordCoding.encoder.encode(record))
            await vault.lock(); try await vault.unlock(passcode: "2468"); await center.openPrivate()
            expect(bench.item(id)?.state.isFailure == true, "Stuck")
            let before = try await Server.stats(place).bytes
            if byLink { let same = center.enqueue(DownloadRequest(url: url, privately: true)); expect(same == id && center.notice == nil, "The same row") } else { center.resume(id) }
            try await bench.done(id)
            let after = try await Server.stats(place).bytes; expect(after == before, "Nothing fetched again: \(before) \(after)")
            try await bench.complete([Wanted(id: id, size: size, seed: 60 + index)], "stuck")
        }
        await center.closePrivate(); await vault.lock()
    }

    await section("public records that cannot be written") { bench in
        let center = bench.center, full = POSIXError(.ENOSPC)
        StorageFaults.hook = { step in if case .rename(_, let to) = step, to.lastPathComponent == "record.json" { throw full } }
        let ids = center.enqueue((0..<4).map { DownloadRequest(url: Server.file(key(), mega + $0, seed: 70 + $0, "name=p\($0).bin")) })
        for (index, id) in ids.enumerated() {
            try await bench.done(id)
            expect(bench.item(id)?.state == .completed && bench.item(id)?.recordIssue?.contains("28") == true && bench.file("Downloads/p\(index).bin") == Server.bytes(mega + index, seed: 70 + index), "Public: \(String(describing: bench.item(id)))")
        }
        // The list of finished ones cannot be written: the file is still finished, once, also after a restart.
        StorageFaults.hook = { step in if case .rename(_, let to) = step, to.lastPathComponent == "Receipts.json" { throw full } }
        let id = try XCTUnwrap(center.enqueue(DownloadRequest(url: Server.file(key(), mega, seed: 80, "name=listed.bin")))); try await bench.done(id)
        expect(bench.item(id)?.state == .completed && bench.leftovers == [id.uuidString], "Saved: \(String(describing: bench.item(id)?.state)) \(bench.leftovers)")
        try await bench.relaunch(); StorageFaults.hook = nil
        try await bench.done(id); expect(bench.item(id)?.state == .completed, "After a restart: \(String(describing: bench.item(id)?.state))")
        await bench.center.writer.flush()
        let names = Bench.names(bench.store.root.appendingPathComponent("Downloads")); expect(names.filter { $0.hasPrefix("listed") } == ["listed.bin"], "Once: \(names)")
        // A number JSON has no word for.
        var record = DownloadRecord(id: UUID(), source: Server.file("a", 1), kind: .stream, name: "endless"); record.capture = CaptureState(expected: .infinity)
        let read = try RecordCoding.decoder.decode(DownloadRecord.self, from: RecordCoding.encoder.encode(record)); expect(read.capture?.expected == .infinity, "Endless")
    }

    await section("the same link again") { bench in
        try await again(bench, privately: false)
    }
    await section("the same link again, private") { bench in
        try await bench.vault.setup(passcode: "2468"); await bench.center.openPrivate()
        try await again(bench, privately: true)
        await bench.center.closePrivate(); await bench.vault.lock()
    }

    await section("a link that differs in its signature") { bench in
        let center = bench.center, size = 12 * mega, page = URL(string: "https://site.example/page")!
        func link(_ place: String, _ sign: Int) -> URL { Server.file(place, size, seed: 1, "rate=2500000&etag=none&modified=0&name=signed.bin&sign=\(sign)") }
        @MainActor func fail(_ place: String) async throws -> UUID {
            let id = try XCTUnwrap(center.enqueue(DownloadRequest(url: link(place, 90), page: page)))
            try await bench.until("some megabytes") { (bench.item(id)?.received ?? 0) > Int64(4 * mega) }
            center.pause(id); try await bench.until("paused") { center.running.isEmpty && bench.item(id)?.state == .paused }
            center.records[id]?.paused = false; center.records[id]?.expired = true; center.update(id) { $0.state = .expired }
            return id
        }
        // Another file behind it: the old one is as it was, the new one a download of its own.
        let first = try await fail(key()), kept = bench.item(first)?.received ?? 0
        let place = String(center.records[first]!.source.absoluteString.split(separator: "&")[0].split(separator: "=")[1])
        _ = center.enqueue(DownloadRequest(url: link(place, 91), page: page))
        try await bench.until("two rows") { center.entries.count == 2 }
        let second = center.entries.first { $0.id != first }?.id; try await bench.done(second)
        expect(bench.item(second)?.state == .completed && bench.file("Downloads/signed.bin") == Server.bytes(size, seed: 91), "New link: \(String(describing: bench.item(second)))")
        expect(bench.item(first)?.state == .expired && bench.item(first)?.received == kept && center.records[first]?.source == link(place, 90), "Old one: \(String(describing: bench.item(first)))")
        center.remove(first)
        // Another page: never the same download.
        let third = try await fail(key()); let apart = Server.file(key(), 5, "name=x.bin"); expect(center.enqueue(DownloadRequest(url: apart, page: page)) != third, "Another address")
        expect(DownloadPolicy.sameUnsigned(URL(string: "https://a.b/c?x=1&sig=2")!, URL(string: "https://a.b/c?sig=9&x=1&expires=4")!) && !DownloadPolicy.sameUnsigned(URL(string: "https://a.b/c?x=1&sig=2")!, URL(string: "https://a.b/c?x=2&sig=2")!)
               && !DownloadPolicy.sameUnsigned(URL(string: "https://a.b/c?sig=1")!, URL(string: "https://a.b/d?sig=2")!), "Which part is the signature")
        // The same file: goes on in its row with what it has.
        let place3 = String(center.records[third]!.source.absoluteString.split(separator: "&")[0].split(separator: "=")[1])
        let fresh = URL(string: link(place3, 90).absoluteString + "&expires=99")!, before = try await Server.stats(place3)
        let retained = center.records[third]?.file?.done ?? 0
        expect(retained >= Int64(BlockMap.size), "The stopped download really holds complete blocks")
        expect(center.enqueue(DownloadRequest(url: fresh, page: page)) == third && center.notice == nil, "The same row")
        try await bench.done(third); expect(bench.item(third)?.state == .completed, "Went on: \(String(describing: bench.item(third)))")
        let after = try await Server.stats(place3)
        // These addresses have no validator. One whole response is required to compare
        // all saved blocks without mixing independent requests (not a sparse sample).
        expect(after.bytes - before.bytes == Int64(size) && after.requests == before.requests + 1 && after.ranges.last == "-",
               "One coherent unversioned response: \(after.bytes - before.bytes) bytes, \(after.requests - before.requests) requests, \(after.ranges)")
        let path: String? = { if case .publicPath(let path)? = bench.item(third)?.location { return path }; return nil }()
        expect(path.flatMap(bench.file) == Server.bytes(size, seed: 90) && bench.leftovers.allSatisfy { $0 != third.uuidString },
               "Exact published replacement bytes and no staging leftovers")
    }

    await section("names") { bench in
        let center = bench.center, vault = bench.vault, folder = bench.store.root.appendingPathComponent("Downloads")
        center.change { $0.activeDownloads = 10; $0.subtitles = .all; $0.subtitlePlace = .beside }
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("same.bin"), withIntermediateDirectories: true)
        // Many at once from different links, differing in capitals, beside a folder of that name.
        let ids = center.enqueue((0..<8).map { DownloadRequest(url: Server.file(key(), 40_000, seed: 100 + $0, "name=" + ($0 % 2 == 0 ? "same.bin" : "Same.BIN"))) })
        for id in ids { try await bench.done(id) }
        let names = Bench.names(folder)
        expect(ids.count == 8 && ids.allSatisfy { bench.item($0)?.state == .completed } && names.count == 9 && Set(names.map(FileNaming.key)).count == 9, "Numbered: \(names)")
        for (index, id) in ids.enumerated() { guard case .publicPath(let path)? = bench.item(id)?.location else { continue }; expect(bench.file(path) == Server.bytes(40_000, seed: 100 + index), "Each its own bytes") }
        // Streams and their subtitles.
        let shows = (0..<2).map { _ in center.enqueue(DownloadRequest(url: Server.hls("a10/master/master.m3u8", "token=1"), title: "Show", kind: .stream, mediaIntent: true)) }
        for id in shows { try await bench.done(id); expect(bench.item(id)?.state == .completed, "Stream \(String(describing: bench.item(id)))") }
        let videos = Bench.names(folder).filter { $0.hasPrefix("Show") }; expect(videos.count == 4 && videos.filter { $0.hasSuffix(".vtt") }.count == 2, "Videos and subtitles: \(videos)")
        // WebKit's own.
        for text in ["one", "two"] {
            let source = URL(string: "https://site.example/form")!, id = center.beginExternal(name: "form.txt", source: source, privately: false)
            let file = try await center.publicWebDestination(id, name: "form.txt", source: source); try Data(text.utf8).write(to: file)
            await center.finishExternal(id, file: file, name: "form.txt"); try await bench.done(id)
        }
        expect(bench.file("Downloads/form.txt") == Data("one".utf8) && bench.file("Downloads/form (1).txt") == Data("two".utf8), "WebKit: \(Bench.names(folder))")
        // One that failed gives its row to the next.
        let failed = center.beginExternal(name: "f.txt", source: URL(string: "https://site.example/f")!, privately: false); center.failExternal(failed, error: URLError(.timedOut))
        let next = center.beginExternal(name: "f.txt", source: URL(string: "https://site.example/f")!, privately: false)
        expect(center.entry(failed) == nil && center.entry(next) != nil, "Took its place"); center.failExternal(next, error: CancellationError())
        // A file where the folder should be.
        try Data("x".utf8).write(to: bench.store.root.appendingPathComponent("Kind"))
        for _ in 0..<2 { let id = center.enqueue(DownloadRequest(url: Server.file(key(), 9, "name=in.bin"), destination: .publicFolder("Kind/Deep"))); try await bench.done(id); expect(bench.item(id)?.state == .completed, "Blocked folder: \(String(describing: bench.item(id)?.state))") }
        expect(Bench.names(bench.store.root.appendingPathComponent("Kind (1)/Deep")) == ["in (1).bin", "in.bin"], "Beside it")
        // The private library.
        try await vault.setup(passcode: "2468")
        _ = try await vault.importData(Data("a file".utf8), name: "Downloads", parent: nil)
        await center.openPrivate()
        let hidden = center.enqueue((0..<6).map { DownloadRequest(url: Server.file(key(), 40_000, seed: 200 + $0, "name=" + ($0 % 2 == 0 ? "same.bin" : "SAME.bin")), privately: true) })
        for id in hidden { try await bench.done(id) }
        let web = try StagingArea.freshURL(); try Data("web".utf8).write(to: web)
        let external = center.beginExternal(name: "same.bin", source: nil, privately: true); await center.finishExternal(external, file: web, name: "same.bin")
        var places = Set<UUID?>(), titles = Set<String>()
        for id in hidden + [external] { guard case .vaultItem(let saved)? = bench.item(id)?.location else { expect(false, "Private: \(String(describing: bench.item(id)))"); continue }; let item = try await vault.item(saved); places.insert(item.parent); titles.insert(FileNaming.key(item.name)) }
        expect(places.count == 1 && titles.count == 7, "Private names: \(titles) in \(places.count)")
        await center.closePrivate(); await vault.lock()
    }
}

/// Each row of the owner's table: for one link and for many at once.
@MainActor private func again(_ bench: Bench, privately: Bool) async throws {
    let center = bench.center, mega = 1 << 20
    func key() -> String { UUID().uuidString }
    func request(_ url: URL) -> DownloadRequest { DownloadRequest(url: url, privately: privately) }
    func add(_ url: URL, many: Bool) -> UUID? {
        guard many else { return center.enqueue(request(url)) }
        let ids = center.enqueue([request(url), request(Server.file(key(), 3, "name=other.bin")), request(url)])
        expect(ids.count == 2, "Many: \(ids.count)"); return ids.first
    }
    func bytes(_ id: UUID?) async throws -> Data? {
        switch bench.item(id)?.location {
        case .publicPath(let path)?: return bench.file(path)
        case .vaultItem(let item)?: let reader = try await bench.vault.reader(for: item); let data = try reader.all(limit: 64 << 20); await bench.vault.release(reader); return data
        case nil: return nil
        }
    }
    RetryClock.usual = 0; defer { RetryClock.usual = 9 }
    for many in [false, true] {
        let what = many ? "many" : "one"
        func rows(_ url: URL) -> Int { center.items.count { $0.source == url } }
        // Paused, then running: that row goes on with what it has; a running one stays one.
        let size = 10 * mega, place = key(), paused = Server.file(place, size, seed: 3, "rate=1500000&name=again.bin")
        let id = try XCTUnwrap(add(paused, many: many))
        try await bench.until("some megabytes") { (bench.item(id)?.received ?? 0) > Int64(3 * mega) }
        expect(add(paused, many: many) == id && rows(paused) == 1 && center.notice == nil && center.shown == id, "\(what), running: \(center.notice ?? "")")
        center.pause(id)
        // At once, while it is still stopping.
        expect(add(paused, many: many) == id, "\(what), stopping"); try await bench.until("goes on") { bench.item(id)?.state == .downloading }
        center.pause(id); try await bench.until("paused") { bench.item(id)?.state == .paused && center.running[id] == nil }
        expect(add(paused, many: many) == id && center.notice == nil, "\(what), paused"); try await bench.done(id)
        expect(try await bytes(id) == Server.bytes(size, seed: 3) && rows(paused) == 1, "\(what), went on: \(String(describing: bench.item(id)))")
        let sent = try await Server.stats(place).bytes; expect(sent < Int64(size + 6 * mega), "\(what), kept bytes: \(sent)")
        // Finished: another copy with a number. Twice within a moment is once.
        center.doubleTap = 0
        let copy = try XCTUnwrap(add(paused, many: many)); expect(copy != id && center.notice == nil, "\(what), finished: a new row"); center.doubleTap = 30
        try await bench.done(copy); expect(bench.item(copy)?.state == .completed && bench.item(copy)?.name != bench.item(id)?.name && bench.item(copy)?.name.hasSuffix(".bin") == true, "\(what), numbered: \(bench.item(copy)?.name ?? "") \(bench.item(id)?.name ?? "")")
        expect(try await bytes(copy) == Server.bytes(size, seed: 3), "\(what), copy whole")
        let quick = Server.file(key(), 10, "name=quick.bin"), tapped = add(quick, many: false); try await bench.done(tapped); expect(add(quick, many: many) == tapped && rows(quick) == 1, "\(what), double tap")
        center.doubleTap = 0
        // Run out, and failing again: the real reason, one row.
        let gone = Server.file(key(), mega, "once=1&drop=200000&name=gone.bin"), lost = try XCTUnwrap(add(gone, many: many)); try await bench.until("run out") { bench.item(lost)?.state == .expired || bench.item(lost)?.wait != nil }
        expect(add(gone, many: many) == lost && center.notice == nil, "\(what), run out"); try await bench.done(lost)
        expect(bench.item(lost)?.state == .expired && rows(gone) == 1, "\(what), its reason: \(String(describing: bench.item(lost)?.state))"); center.remove(lost)
        // Failed for good, then fine: from the failure to a file in the same row.
        let busy = Server.file(key(), mega, seed: 5, "fail=1&name=busy.bin"), late = try XCTUnwrap(add(busy, many: many)); try await bench.until("waits for another try") { bench.item(late)?.wait != nil }
        expect(add(busy, many: many) == late, "\(what), failed"); try await bench.done(late); expect(try await bytes(late) == Server.bytes(mega, seed: 5) && rows(busy) == 1, "\(what), after a failure: \(String(describing: bench.item(late)))")
        // Changed on the server: begins from nothing by itself.
        let place2 = key(), other = Server.file(place2, 8 * mega, seed: 6, "rate=1200000&change=1&changeseed=7&name=changed.bin"), changed = try XCTUnwrap(add(other, many: many)); center.setConnections(1, for: changed)
        try await bench.until("some of it") { (bench.item(changed)?.received ?? 0) > Int64(2 * mega) }
        center.pause(changed); try await bench.until("paused") { bench.item(changed)?.state == .paused && center.running[changed] == nil }
        expect(add(other, many: many) == changed, "\(what), changed"); try await bench.done(changed)
        expect(bench.item(changed)?.state == .completed && rows(other) == 1, "\(what), from nothing: \(String(describing: bench.item(changed)))")
        expect(try await bytes(changed) == Server.bytes(8 * mega, seed: 7), "\(what), the new version")
        // After a restart of the list the link is still known.
        let held = Server.file(key(), 9 * mega, seed: 8, "rate=900000&name=held.bin"), kept = try XCTUnwrap(add(held, many: many)); try await bench.until("started") { (bench.item(kept)?.received ?? 0) > 0 }; center.pause(kept)
        try await bench.until("paused") { center.running[kept] == nil }
        if case .unfinished? = center.known(request(held)) {} else { expect(false, "Told before adding") }
        if case .finished? = center.known(request(paused)) {} else { expect(false, "Told that it was downloaded") }
        center.remove(kept)
    }
    // Another choice of the same stream is another download; so is another profile.
    var stream = DownloadRequest(url: Server.hls("a10/master/master.m3u8", "token=1"), title: "Choice", kind: .stream, mediaIntent: true, selection: StreamSelection(video: "audio"), paused: true); stream.privately = privately
    let sound = center.enqueue(stream); stream.selection = nil; let usual = center.enqueue(stream); stream.session = UUID(); let profile = center.enqueue(stream)
    expect(Set([sound, usual, profile].compactMap { $0 }).count == 3, "Choices and profiles")
    center.remove([sound, usual, profile].compactMap { $0 })
}
