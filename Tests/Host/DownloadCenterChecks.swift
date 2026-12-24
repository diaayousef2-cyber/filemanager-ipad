import Foundation

/// A center on folders of its own, with the real stores.
@MainActor final class Bench {
    let root: URL, store: PublicStore, vault: VaultStore, secrets = MemorySecrets()
    var center: DownloadCenter
    init() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("downloads-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        DownloadSettings().save()
        store = PublicStore(root: root.appendingPathComponent("Public", isDirectory: true), trash: root.appendingPathComponent("Trash", isDirectory: true))
        vault = VaultStore(root: root.appendingPathComponent("Private", isDirectory: true), keys: MemoryDeviceKeyStore(), transferRoot: root.appendingPathComponent("Support/Vault Transfers", isDirectory: true))
        center = DownloadCenter(support: root.appendingPathComponent("Support", isDirectory: true), publicStore: store, vault: vault, secrets: secrets)
        try await store.prepare()
        try await loaded()
    }
    deinit { try? FileManager.default.removeItem(at: root) }
    func loaded() async throws { try await until("records loaded", 10) { self.center.receiptsLoaded } }
    /// The app starts again: whatever was in memory is gone.
    func relaunch() async throws {
        for run in center.running.values { run.task.cancel() }
        try await until("stopped", 10) { self.center.running.isEmpty }
        await center.writer.flush()
        let next = DownloadCenter(support: root.appendingPathComponent("Support", isDirectory: true), publicStore: store, vault: vault, secrets: secrets)
        center = next
        try await loaded()
    }
    func until(_ what: String, _ seconds: Double = 60, _ condition: () -> Bool) async throws {
        let end = RateLimiter.clock() + seconds
        while !condition() {
            guard RateLimiter.clock() < end else { expect(false, "Waited in vain: \(what); \(center.items.map { "\($0.name) \($0.state) \($0.received)/\($0.total ?? -1) \($0.detail ?? "")" }) \(center.notice ?? "") \(contents)"); throw CancellationError() }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
    func item(_ id: UUID?) -> DownloadItem? { id.flatMap { center.entry($0)?.item } }
    func done(_ id: UUID?, _ seconds: Double = 60) async throws { try await until("finished", seconds) { [.completed, .expired, .changed].contains(self.item(id)?.state) || self.item(id)?.state.isFailure == true } }
    func file(_ path: String) -> Data? { try? Data(contentsOf: store.root.appendingPathComponent(path)) }
    /// What lies in the folders of unfinished downloads.
    var contents: [String] { leftovers.map { id in id.prefix(4) + ": " + ((try? FileManager.default.contentsOfDirectory(atPath: center.transferRoot.appendingPathComponent(id).path)) ?? []).joined(separator: ", ") } }
    var leftovers: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: center.transferRoot.path)) ?? []).filter { UUID(uuidString: $0) != nil } }
}

private func section(_ name: String, _ body: @MainActor (Bench) async throws -> Void) async {
    if let only = ProcessInfo.processInfo.environment["FM_SECTION"], !name.contains(only) { return }
    let start = RateLimiter.clock()
    do { let bench = try await Bench(); try await body(bench); for run in await bench.center.running.values { run.task.cancel() } }
    catch { expect(false, "\(name): \(error)") }
    note(String(format: "  center: \(name) %.2f s", RateLimiter.clock() - start))
}

func centerChecks() async throws {
    let mega = 1 << 20
    func key() -> String { UUID().uuidString }

    await section("saves, sorts, counts") { bench in
        let center = bench.center
        center.change { $0.organizeByKind = true; $0.rules = [DownloadRule(site: "127.0.0.1", extensions: ["iso"], folder: "Images/Discs")] }
        var announced: [String] = [], after: [DownloadAfterwards] = []
        center.announcer = { announced.append($0.name) }; center.follower = { after.append($1) }
        let ids = center.enqueue([DownloadRequest(url: Server.file(key(), 3 * mega, "name=a.mp4")), DownloadRequest(url: Server.file(key(), mega, seed: 2, "name=disc.iso")),
                                  DownloadRequest(url: Server.file(key(), 5, seed: 3, "name=note.txt"), destination: .publicFolder("Chosen/Place"), afterwards: .open)])
        expect(ids.count == 3 && center.summary.count == 3, "Added \(ids.count)")
        for id in ids { try await bench.done(id) }
        expect(bench.item(ids[0])?.location == .publicPath("Downloads/Videos/a.mp4") && bench.file("Downloads/Videos/a.mp4") == Server.bytes(3 * mega), "Sorted by kind \(String(describing: bench.item(ids[0])))")
        expect(bench.file("Images/Discs/disc.iso") == Server.bytes(mega, seed: 2) && bench.file("Chosen/Place/note.txt") == Server.bytes(5, seed: 3), "Rule and chosen folder \(center.items.map(\.location))")
        expect(Set(announced) == ["a.mp4", "disc.iso", "note.txt"] && after == [.open], "Told about it: \(announced) \(after)")
        expect(center.statistics.files == 3 && center.statistics.bytes == Int64(4 * mega + 5) && bench.leftovers.isEmpty && center.summary == DownloadSummary(), "Statistics \(center.statistics), left \(bench.leftovers)")
        // The same address again is refused, and a copy gets a name of its own.
        expect(center.enqueue(DownloadRequest(url: bench.item(ids[0])!.source!)) == nil && center.notice?.contains("a.mp4") == true, "Already downloaded")
        center.downloadAgain(ids[0])
        let copy = center.entries.first { $0.id != ids[0] && $0.item.source == bench.item(ids[0])!.source }?.id
        try await bench.done(copy); expect(bench.file("Downloads/Videos/a (1).mp4") == Server.bytes(3 * mega), "Copy \(String(describing: bench.item(copy)?.location))")
        try await bench.relaunch()
        expect(bench.center.items.count == 4 && bench.center.items.allSatisfy { $0.state == .completed } && bench.center.statistics.files == 4, "Remembered: \(bench.center.items.count)")
        bench.center.clearFinished(); expect(bench.center.entries.isEmpty && bench.file("Images/Discs/disc.iso") != nil, "Cleared the list, not the files")
    }

    await section("pause, relaunch, resume") { bench in
        let size = 20 * mega + 9, place = key()
        let id = try XCTUnwrap(bench.center.enqueue(DownloadRequest(url: Server.file(place, size, seed: 4, "rate=700000&name=big.bin"), priority: .high, speedLimit: nil)))
        try await bench.until("some megabytes") { (bench.item(id)?.received ?? 0) > Int64(9 * mega) }
        expect((bench.item(id)?.speed ?? 0) > 1_000_000 && bench.center.summary.running == 1 && (bench.center.summary.fraction ?? 0) > 0.2, "Numbers while running \(bench.center.summary)")
        bench.center.pause(id)
        try await bench.until("paused") { bench.item(id)?.state == .paused && bench.center.running.isEmpty }
        let kept = bench.item(id)?.received ?? 0
        try await bench.relaunch()
        expect(bench.item(id)?.state == .paused && bench.item(id)?.priority == .high && (bench.item(id)?.received ?? 0) >= kept - Int64(mega), "After a relaunch: \(String(describing: bench.item(id))) had \(kept)")
        bench.center.resume(id); try await bench.done(id)
        expect(bench.file("Downloads/big.bin") == Server.bytes(size, seed: 4), "Bytes after a relaunch")
        let stats = try await Server.stats(place); expect(stats.bytes < Int64(size + 4 * mega), "Nothing fetched twice: \(stats.bytes) of \(size)")
    }

    await section("queue, order, times") { bench in
        let center = bench.center
        center.change { $0.activeDownloads = 1 }
        var order: [String] = []; center.announcer = { order.append($0.name) }
        let ids = center.enqueue((1...5).map { DownloadRequest(url: Server.file(key(), 2 * mega, seed: $0, "rate=6000000&name=\($0).bin")) })
        center.setPriority(.high, for: [ids[3]]); center.move([ids[4]], before: ids[1])
        for id in ids { try await bench.done(id) }
        expect(order == ["1.bin", "4.bin", "5.bin", "2.bin", "3.bin"], "Order \(order)")
        let slow = try XCTUnwrap(center.enqueue(DownloadRequest(url: Server.file(key(), 30 * mega, "rate=500000&name=slow.bin"))))
        let later = try XCTUnwrap(center.enqueue(DownloadRequest(url: Server.file(key(), mega, "name=later.bin"), startAt: Date().addingTimeInterval(1.5))))
        try await bench.until("slow one runs") { bench.item(slow)?.state == .downloading }
        guard case .until? = bench.item(later)?.wait else { expect(false, "Waits for its time"); return }
        let now = try XCTUnwrap(center.enqueue(DownloadRequest(url: Server.file(key(), mega, "name=now.bin"))))
        center.startNow(now)
        try await bench.done(now); expect(bench.item(slow)?.state != .paused && (bench.item(slow)?.received ?? 0) < Int64(30 * mega), "Start Now gives way again")
        center.pause(slow); try await bench.done(later)
        // What the list shows of it.
        let all = DownloadListing(center.entries, privately: false)
        expect(all.stopped.map(\.name) == ["slow.bin"] && all.finished.count == 7 && all.running.isEmpty && DownloadListing(center.entries, privately: true).isEmpty, "Sections \(all.all.map(\.name))")
        expect(DownloadListing(center.entries, privately: false, filter: .finished, query: "LATER").finished.map(\.name) == ["later.bin"] && DownloadListing(center.entries, privately: false, filter: .problems).isEmpty, "Search and filter")
        expect(DownloadListing(center.entries, privately: false, category: .video).isEmpty && DownloadListing(center.entries, privately: false, sort: .name).finished.first?.name == "1.bin", "Kind and order")
        expect(bench.item(slow)?.status.hasPrefix("Paused") == true && center.badged == false, "Words: \(bench.item(slow)?.status ?? "")")
        // Outside the hours nothing runs; Start Now does.
        let calendar = Calendar.current, minute = calendar.component(.hour, from: Date()) * 60 + calendar.component(.minute, from: Date())
        center.resume(slow); try await bench.until("runs again") { bench.item(slow)?.state == .downloading }
        center.change { $0.schedule = DownloadSchedule(enabled: true, start: (minute + 120) % 1440, stop: (minute + 180) % 1440) }
        try await bench.until("stopped by the hours") { bench.item(slow)?.state == .queued && bench.item(slow)?.wait != nil && center.running.isEmpty }
        center.startNow(slow); try await bench.until("runs outside the hours") { bench.item(slow)?.state == .downloading }
        center.change { $0.schedule.enabled = false }
        // Limits of one download, live.
        center.setSpeedLimit(100_000, for: slow); try await Task.sleep(for: .seconds(5))
        expect((bench.item(slow)?.speed ?? 0) < 250_000, "Its own limit: \(bench.item(slow)?.speed ?? 0)")
        center.remove(slow); try await bench.until("removed") { bench.leftovers.isEmpty && center.running.isEmpty }
    }

    await section("tries again by itself") { bench in
        RetryClock.usual = 0; defer { RetryClock.usual = 9 }
        let id = try XCTUnwrap(bench.center.enqueue(DownloadRequest(url: Server.file(key(), mega, "fail=1&name=late.bin"))))
        try await bench.until("waits for another try") { if case .retry? = bench.item(id)?.wait { return true }; return false }
        try await bench.relaunch()
        guard case .retry? = bench.item(id)?.wait else { expect(false, "The next try survives a relaunch: \(String(describing: bench.item(id)))"); return }
        NetworkMonitor.shared.update(satisfied: false, expensive: false, path: "")
        expect(bench.center.records[id]?.retryAt != nil, "Offline: keeps waiting")
        NetworkMonitor.shared.update(satisfied: true, expensive: false, path: "")
        try await bench.done(id, 10); expect(bench.item(id)?.state == .completed, "The network is back: \(String(describing: bench.item(id)?.state))")
    }

    await section("links that run out") { bench in
        let size = 14 * mega, link = "key=\(key())&size=\(size)&seed=8&rate=3000000&name=film.bin"
        let page = URL(string: "\(Server.base)/page?link=" + link.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!)!
        let stale = URL(string: "\(Server.base)/signed?\(link)&token=none")!
        let first = try XCTUnwrap(bench.center.enqueue(DownloadRequest(url: stale, page: page)))
        try await bench.done(first); expect(bench.item(first)?.state == .completed && bench.file("Downloads/signed") == nil, "Its page gives the new link: \(String(describing: bench.item(first)?.state))")
        // Without a page the person pastes one; the bytes stay.
        let place = key(), id = try XCTUnwrap(bench.center.enqueue(DownloadRequest(url: Server.file(place, size, seed: 8, "rate=2000000&name=two.bin"))))
        try await bench.until("some megabytes") { (bench.item(id)?.received ?? 0) > Int64(6 * mega) }
        let other = Server.file(key(), size, seed: 9, "name=wrong.bin")
        bench.center.relink(id, to: other); try await bench.done(id)
        expect(bench.item(id)?.state == .changed && (bench.item(id)?.received ?? 0) > Int64(5 * mega), "Another file: \(String(describing: bench.item(id)))")
        let good = key()
        bench.center.relink(id, to: Server.file(good, size, seed: 8, "etag=none&name=two.bin")); try await bench.done(id)
        expect(bench.item(id)?.state == .completed && bench.file("Downloads/two.bin") == Server.bytes(size, seed: 8), "The same file elsewhere: \(String(describing: bench.item(id)))")
        let bytes = try await Server.stats(good).bytes; expect(bytes < Int64(12 * mega), "Kept bytes: \(bytes)")
        // Another place takes over when the first one closes.
        let mirror = Server.file(key(), size, seed: 8)
        let two = try XCTUnwrap(bench.center.enqueue(DownloadRequest(url: Server.file(key(), size, seed: 8, "once=1&drop=5000000&name=three.bin"), mirrors: [mirror])))
        try await bench.done(two); expect(bench.item(two)?.state == .completed && bench.file("Downloads/three.bin") == Server.bytes(size, seed: 8), "Mirror: \(String(describing: bench.item(two)))")
    }

    await section("checksums and sign-in") { bench in
        let good = try FileDigest.hex(.sha256, length: UInt64(2 * mega)) { offset, count in Server.bytes(2 * mega, seed: 5).dropFirst(Int(offset)).prefix(count) }
        let right = try XCTUnwrap(bench.center.enqueue(DownloadRequest(url: Server.file(key(), 2 * mega, seed: 5, "name=right.bin"), checksum: ChecksumClaim(good))))
        try await bench.done(right); expect(bench.item(right)?.verified == "SHA-256", "Checked: \(String(describing: bench.item(right)))")
        let wrong = try XCTUnwrap(bench.center.enqueue(DownloadRequest(url: Server.file(key(), 2 * mega, seed: 5, "digest=wrong&name=wrong.bin"))))
        try await bench.done(wrong); expect(bench.item(wrong)?.wrongSum == true && bench.file("Downloads/wrong.bin") == nil, "The server's own sum: \(String(describing: bench.item(wrong)?.state))")
        bench.center.keepAnyway(wrong); try await bench.done(wrong); expect(bench.item(wrong)?.state == .completed && bench.file("Downloads/wrong.bin") != nil, "Kept anyway")
        let id = try XCTUnwrap(bench.center.enqueue(DownloadRequest(url: Server.file(key(), mega, "auth=basic&name=locked.bin"))))
        try await bench.done(id); expect(bench.item(id)?.wantsLogin == true, "Asks for a password")
        bench.center.signIn(DownloadLogin(user: "ann", password: "se:cret"), for: id)
        expect(bench.secrets.count == 1, "Kept outside the record")
        await bench.center.writer.flush()
        if let record = try? String(contentsOf: bench.center.writer.folder(id).appendingPathComponent("record.json"), encoding: .utf8) { expect(!record.contains("se:cret"), "A password in an open file") }
        try await bench.done(id); expect(bench.item(id)?.state == .completed && bench.secrets.count == 0, "Signed in, and forgotten afterwards")
        // Looking first.
        let look = try await bench.center.probe(Server.file(key(), 5_000, "name=Größe.pdf&ctype=application/pdf&digest=right"), page: nil, session: nil, userAgent: nil)
        expect(look.name == "Größe.pdf" && look.size == 5_000 && look.resumable && look.checksum != nil && !look.isPage, "Looked: \(look)")
        let plain = try await bench.center.probe(Server.file(key(), 5_000, "ranges=refuse"), page: nil, session: nil, userAgent: nil); expect(!plain.resumable && plain.size == 5_000, "Looked: \(plain)")
        let links = try await bench.center.links(on: URL(string: "\(Server.base)/page?link=key%3Da%26size%3D9")!, session: nil, userAgent: nil); expect(links.count == 2 && links[1].title == "The file", "Links \(links)")
    }

    await section("private downloads") { bench in
        let center = bench.center, vault = bench.vault, size = 10 * mega + 3, place = key()
        try await vault.setup(passcode: "2468"); await center.openPrivate()
        expect(center.vaultOpen && center.summary == DownloadSummary(), "Open")
        let open = try XCTUnwrap(center.enqueue(DownloadRequest(url: Server.file(key(), 40 * mega, "rate=400000&name=public.bin"))))
        let id = try XCTUnwrap(center.enqueue(DownloadRequest(url: Server.file(place, size, seed: 6, "rate=1500000&auth=basic&name=secret.bin"), privately: true, secrets: DownloadSecrets(login: .init(user: "ann", password: "se:cret")))))
        expect(center.visible.map(\.id) == [id] && center.summary.count == 1 && bench.secrets.count == 0, "Only the open library shows")
        try await bench.until("some megabytes") { (bench.item(id)?.received ?? 0) > Int64(4 * mega) }
        let closing = RateLimiter.clock()
        await center.closePrivate(); await vault.lock()
        let closed = RateLimiter.clock() - closing; expect(closed < 3, "The lock waits for nothing: \(closed) s")
        expect(center.entry(id) == nil && center.visible.map(\.id) == [open] && !center.items.contains { $0.isPrivate }, "Nothing private is left")
        let traces = bench.leftovers; expect(traces == [open.uuidString], "Nor on the public side: \(traces)")
        try await vault.unlock(passcode: "2468"); await center.openPrivate()
        let resumed = RateLimiter.clock()
        try await bench.done(id)
        note(String(format: "    locked in %.2f s, went on for %.2f s", closed, RateLimiter.clock() - resumed))
        guard case .vaultItem(let saved)? = bench.item(id)?.location else { expect(false, "Not saved privately: \(String(describing: bench.item(id)))"); return }
        let reader = try await vault.reader(for: saved)
        expect(try reader.all(limit: size + 10) == Server.bytes(size, seed: 6), "Private bytes")
        await vault.release(reader)
        let stats = try await Server.stats(place); expect(stats.bytes < Int64(size + 3 * mega), "Resumed after the lock: \(stats.bytes)")
        expect(center.statistics.files == 0 && bench.file("Downloads/secret.bin") == nil, "No public trace")
        center.remove(open); await center.closePrivate(); await vault.lock()
    }

    await section("leaving and returning") { bench in
        let size = 12 * mega, id = try XCTUnwrap(bench.center.enqueue(DownloadRequest(url: Server.file(key(), size, "rate=1500000&name=away.bin"))))
        try await bench.until("runs") { (bench.item(id)?.received ?? 0) > Int64(2 * mega) }
        var idle = false; bench.center.onBackgroundIdle = { idle = true }
        bench.center.enteredBackground(); await bench.center.checkpointForBackground()
        try await bench.until("idle") { idle }; expect(bench.item(id)?.state == .paused && bench.center.records[id]?.paused == false, "Stopped, not paused")
        bench.center.becameActive(); try await bench.done(id); expect(bench.file("Downloads/away.bin") == Server.bytes(size), "Goes on after the return")
        // A record that cannot be read keeps its bytes until the person removes it.
        let broken = UUID(), folder = bench.center.transferRoot.appendingPathComponent(broken.uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("{".utf8).write(to: folder.appendingPathComponent("record.json")); try Data("bytes".utf8).write(to: folder.appendingPathComponent("data"))
        try await bench.relaunch(); expect(bench.item(broken)?.state.isFailure == true && bench.leftovers == [broken.uuidString], "Told, and kept: \(bench.leftovers)")
        bench.center.remove(broken); try await bench.until("removed on request") { bench.leftovers.isEmpty }
    }
}

struct Missing: Error {}
func XCTUnwrap<T>(_ value: T?) throws -> T { guard let value else { throw Missing() }; return value }
