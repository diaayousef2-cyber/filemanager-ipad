import Foundation
#if canImport(AVFoundation)
import AVFoundation
#endif

/// Real streams and files of the open web, downloaded and joined by the shipping engine. Not one of the ordinary
/// checks: it runs only with a list (`FM_SITES`: [{name, url, page?, quality?, kind?}]), and says what came of each.
private struct Site: Decodable { var name: String, url: URL, page: URL?, quality: String?, kind: String?, connections: Int? }

func siteChecks() async throws {
    let environment = ProcessInfo.processInfo.environment
    guard let list = environment["FM_SITES"] else { return }
    let only = environment["FM_SITE"]
    let sites = try JSONDecoder().decode([Site].self, from: Data(contentsOf: URL(fileURLWithPath: list))).filter { only == nil || $0.name.contains(only!) }
    let folder = URL(fileURLWithPath: environment["FM_SITES_OUT"] ?? FileManager.default.temporaryDirectory.path, isDirectory: true)
    let limit = Double(environment["FM_SITES_SECONDS"] ?? "") ?? 420
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    await withTaskGroup(of: Void.self) { group in
        var waiting = sites[...]
        func next() { if let site = waiting.popFirst() { group.addTask { await one(site, folder: folder, limit: limit) } } }
        for _ in 0..<(Int(environment["FM_SITES_JOBS"] ?? "") ?? 3) { next() }
        while await group.next() != nil { next() }
    }
}

@MainActor private func one(_ site: Site, folder: URL, limit: Double) async {
    let start = RateLimiter.clock()
    var facts = ""
    func tell(_ passed: Bool, _ text: String) {
        checks += 1; if !passed { failures += 1 }
        note("SITE\t\(passed ? "ok" : "FAILED")\t\(site.name)\t\(String(format: "%.0f s", RateLimiter.clock() - start))\t\(text)\(facts)")
    }
    do {
        let bench = try await Bench(), center = bench.center
        let quality = site.quality.flatMap(BrowserDownloadQuality.init(rawValue:)) ?? .best
        center.change { $0.quality = quality; $0.subtitles = .none }
        var request = DownloadRequest(url: site.url, page: site.page, title: site.name, kind: site.kind == "file" ? .file : .stream, mediaIntent: true)
        request.connections = site.connections
        if request.kind == .stream {
            let http = TransferHTTP(identity: .init(cookies: [], context: DownloadContext(page: site.page), player: true))
            if let stream = try? await StreamInspector.inspect(site.url, http: http) {
                let selection = stream.options.defaultSelection(maximumHeight: quality.height)
                let said = stream.options.estimatedBytes(selection), found = try? await StreamInspector.measure(stream, selection: selection, http: http)
                facts = "\tsaid \((said ?? 0) / 1_000_000) MB, measured \(((found ?? 0) ?? 0) / 1_000_000) MB"
            }
            http.close()
        }
        guard let id = center.enqueue(request) else { return tell(false, "not added: \(center.notice ?? "")") }
        let end = RateLimiter.clock() + limit
        while RateLimiter.clock() < end, let state = bench.item(id)?.state, state != .completed, !state.needsAttention { try await Task.sleep(for: .milliseconds(200)) }
        guard let item = bench.item(id) else { return tell(false, "gone") }
        guard item.state == .completed, case .publicPath(let path)? = item.location else {
            return tell(false, "\(item.state) \(item.received / 1_000_000) of \((item.total ?? 0) / 1_000_000) MB \(item.wait.map { "\($0)" } ?? "") \(item.detail ?? "")")
        }
        let file = bench.store.root.appendingPathComponent(path), kept = folder.appendingPathComponent(site.name + "." + file.pathExtension)
        try? FileManager.default.removeItem(at: kept)
        try FileManager.default.moveItem(at: file, to: kept)
        let size = (try? FileManager.default.attributesOfItem(atPath: kept.path)[.size] as? Int64) ?? 0
        let (plays, seen) = await look(kept)
        tell(plays, "\((size ?? 0) / 1_000_000) MB .\(kept.pathExtension) \(seen) \(item.detail ?? "")")
        if environmentKeeps == false { try? FileManager.default.removeItem(at: kept) }
    } catch { tell(false, "\(error)") }
}

private let environmentKeeps = ProcessInfo.processInfo.environment["FM_SITES_KEEP"] != nil

/// Whether Apple's player reads the saved file, up to a picture near its end.
private func look(_ file: URL) async -> (Bool, String) {
    #if canImport(AVFoundation)
    guard ["mp4", "m4v", "mov", "m4a"].contains(file.pathExtension) else { return (true, "not looked at") }
    do {
        let asset = AVURLAsset(url: file), length = try await asset.load(.duration).seconds
        guard length > 1 else { return (false, "no length") }
        guard try await !asset.loadTracks(withMediaType: .video).isEmpty else { return (true, String(format: "sound, %.0f s", length)) }
        let sound = try await asset.loadTracks(withMediaType: .audio).count
        let maker = AVAssetImageGenerator(asset: asset)
        maker.maximumSize = CGSize(width: 320, height: 320)
        let (picture, time) = try await maker.image(at: CMTime(seconds: length * 0.93, preferredTimescale: 600))
        return (picture.width > 0, String(format: "%.0f s, %d sound, picture at %.0f s", length, sound, time.seconds))
    } catch { return (false, "does not play: \(error.localizedDescription)") }
    #else
    return (true, "not looked at")
    #endif
}
