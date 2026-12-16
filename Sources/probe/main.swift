import AVFoundation
import FileManagerCore
import UniformTypeIdentifiers

final class Loader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    enum Mode: String, CaseIterable { case old, partial, push }
    final class Job { let r: AVAssetResourceLoadingRequest; var offset: UInt64; let end: UInt64; var served = 0; init(_ r: AVAssetResourceLoadingRequest, _ o: UInt64, _ e: UInt64) { self.r = r; offset = o; end = e } }
    let data: Data, mode: Mode, q = DispatchQueue(label: "q"); var jobs: [Job] = []; var running = false
    var log: [String] = [], bytes = 0, cancels = 0
    let t0 = Date()
    init(_ d: Data, _ m: Mode) { data = d; mode = m }
    func resourceLoader(_ l: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource r: AVAssetResourceLoadingRequest) -> Bool {
        if let i = r.contentInformationRequest { i.contentType = UTType.mpeg4Movie.identifier; i.contentLength = Int64(data.count); i.isByteRangeAccessSupported = true }
        guard let d = r.dataRequest else { r.finishLoading(); return true }
        let o = UInt64(d.requestedOffset), e = d.requestsAllDataToEndOfResource ? UInt64(data.count) : min(UInt64(data.count), o + UInt64(d.requestedLength))
        log.append(String(format: "%.2f %llu+%llu all=%d", Date().timeIntervalSince(t0), o, e - o, d.requestsAllDataToEndOfResource ? 1 : 0))
        if mode == .old {
            if e - o > 64 << 20 { r.finishLoading(with: NSError(domain: "too", code: 1)); return true }
            var c = o; while c < e, !r.isCancelled { let n = min(UInt64(1 << 20), e - c); d.respond(with: data.subdata(in: Int(c)..<Int(c + n))); c += n; bytes += Int(n) }
            if !r.isCancelled { r.finishLoading() }; return true
        }
        jobs.append(Job(r, o, e)); if !running { running = true; q.async { self.serve() } }
        return true
    }
    func resourceLoader(_ l: AVAssetResourceLoader, didCancel r: AVAssetResourceLoadingRequest) { cancels += 1; jobs.removeAll { $0.r === r } }
    func serve() {
        guard let j = jobs.last else { running = false; return }
        let n = min(UInt64(j.served == 0 ? 256 << 10 : 1 << 20), j.end - j.offset)
        if j.r.isCancelled { jobs.removeAll { $0 === j } } else {
            j.r.dataRequest!.respond(with: data.subdata(in: Int(j.offset)..<Int(j.offset + n))); j.offset += n; j.served += Int(n); bytes += Int(n)
            if j.offset >= j.end || (mode == .partial && j.served >= 24 << 20) { j.r.finishLoading(); jobs.removeAll { $0 === j } }
        }
        q.async { self.serve() }
    }
}
@MainActor func seekTest(_ asset: AVURLAsset, _ name: String, loader: Loader?) async {
    let t = Date()
    let playable = (try? await asset.load(.isPlayable)) ?? false
    let dur = (try? await asset.load(.duration).seconds) ?? -1
    print("== \(name) playable=\(playable) duration=\(dur) load=\(Date().timeIntervalSince(t))")
    if playable {
        let item = AVPlayerItem(asset: asset), p = AVPlayer(playerItem: item)
        let out = AVPlayerItemVideoOutput(pixelBufferAttributes: nil); item.add(out)
        item.preferredForwardBufferDuration = 6
        var w = 0; while item.status == .unknown, w < 200 { try? await Task.sleep(for: .milliseconds(20)); w += 1 }
        print("ready", item.status.rawValue, Date().timeIntervalSince(t), item.error as Any)
        for f in [0.0, 0.5, 0.9, 0.1, 0.7] {
            let target = CMTime(seconds: dur * f, preferredTimescale: 600), s = Date()
            let ok = await p.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
            var got = false, k = 0
            while k < 100 { if out.copyPixelBuffer(forItemTime: p.currentTime(), itemTimeForDisplay: nil) != nil { got = true; break }; try? await Task.sleep(for: .milliseconds(10)); k += 1 }
            print(String(format: "seek %.1f ok=%d at=%.3f frame=%d %.3fs", target.seconds, ok ? 1 : 0, p.currentTime().seconds, got ? 1 : 0, Date().timeIntervalSince(s)))
        }
        p.play(); try? await Task.sleep(for: .seconds(3)); print("after 3s play at", p.currentTime().seconds, "status", p.timeControlStatus.rawValue, "mem", mem()); p.pause(); p.replaceCurrentItem(with: nil)
        let g = AVAssetImageGenerator(asset: asset); g.requestedTimeToleranceBefore = .zero; g.requestedTimeToleranceAfter = .zero
        do { let r = try await g.image(at: .zero); print("image at zero ok", r.actualTime.seconds) } catch { print("image at zero FAILED", error.localizedDescription) }
    }
    if let loader { loader.q.sync { print("requests \(loader.log.count) cancels \(loader.cancels) served \(loader.bytes >> 20) MB"); loader.log.prefix(14).forEach { print("  ", $0) } } }
}
func mem() -> Int { var i = task_vm_info_data_t(); var c = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / 4); _ = withUnsafeMutablePointer(to: &i) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(c)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &c) } }; return Int(i.phys_footprint >> 20) }

let args = CommandLine.arguments
for ts in args.dropFirst(2) {
    let url = URL(fileURLWithPath: ts), out = URL(fileURLWithPath: ts + ".mp4")
    let t = Date()
    let m = MP4Muxer(inputs: [.init { TSSampleSource(try FileByteSource(url: url)) }])
    let sum = try m.prepare(); print("mux", ts, sum.length, sum.duration, "prepare", Date().timeIntervalSince(t))
    FileManager.default.createFile(atPath: out.path, contents: nil)
    let h = try FileHandle(forWritingTo: out), r = try m.reader()
    while true { let d = try r.read(4 << 20); if d.isEmpty { break }; try h.write(contentsOf: d) }
    print("total", Date().timeIntervalSince(t))
    await seekTest(AVURLAsset(url: out), "muxed " + ts, loader: nil)
}
let big = try Data(contentsOf: URL(fileURLWithPath: args[1]), options: .mappedIfSafe)
for mode in Loader.Mode.allCases {
    let loader = Loader(big, mode), asset = AVURLAsset(url: URL(string: "fm-x://local/\(mode.rawValue).mp4")!)
    asset.resourceLoader.setDelegate(loader, queue: loader.q)
    await seekTest(asset, "loader " + mode.rawValue, loader: loader)
}
