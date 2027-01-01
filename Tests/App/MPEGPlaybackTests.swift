import XCTest
import UIKit
import VLCKit
import FileManagerCore
@testable import FileManager

/// MPEG recordings in the real player, with VLC: program and transport streams, bare video, clocks that start hours in
/// and files joined from two. Public and private ones have to show their length, move, and go where they are told.
@MainActor final class MPEGPlaybackTests: XCTestCase {
    private func fixture(_ type: String) throws -> Data {
        try Data(contentsOf: XCTUnwrap(Bundle.main.url(forResource: "clip-mpeg", withExtension: type, subdirectory: "WorkspaceMedia")))
    }
    private func moved(_ data: Data, by seconds: Double) throws -> Data {
        let info = try XCTUnwrap(MPEGInfo.probe(size: UInt64(data.count)) { data.subdata(in: Int($0)..<(Int($0) + $1)) })
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(info.cacheData)) as? [String: Any])
        fields["pieces"] = [["start": 0, "shift": Int(seconds * 90_000)]]
        let other = try XCTUnwrap(MPEGInfo(cached: JSONSerialization.data(withJSONObject: fields)))
        var data = data; data.withUnsafeMutableBytes { other.patch($0, at: 0) }; return data
    }
    /// The video of a program stream without its packets.
    private func bare(_ data: Data) -> Data {
        let b = [UInt8](data); var out = Data(), i = 0
        while i + 9 < b.count {
            guard b[i] == 0, b[i+1] == 0, b[i+2] == 1 else { i += 1; continue }
            if b[i+3] == 0xBA { i += 14 + Int(b[i+13] & 7); continue }
            guard b[i+3] >= 0xBB else { i += 4; continue }
            let end = min(b.count, i + 6 + Int(b[i+4]) << 8 + Int(b[i+5]))
            if b[i+3] == 0xE0 { out.append(contentsOf: b[min(end, i + 9 + Int(b[i+8]))..<end]) }
            i = end
        }
        return out
    }

    func testProgramStream() async throws { try await play("plain.mpg", fixture("mpg"), length: 12) }
    func testProgramStreamThatBeginsHoursIn() async throws { try await play("late.mpg", moved(fixture("mpg"), by: 36_000), length: 12) }
    func testJoinedProgramStreams() async throws { let clip = try fixture("mpg"); try await play("joined.mpg", clip + moved(clip, by: 300), length: 24) }
    func testBareVideo() async throws { try await play("bare.mpg", bare(fixture("mpg")), length: 12) }
    func testTransportStreamUnderAnotherName() async throws { try await play("transport.mpg", fixture("ts"), length: 8) }
    func testJoinedTransportStreams() async throws { let clip = try fixture("ts"); try await play("joined.ts", clip + clip, length: 16) }

    private func play(_ name: String, _ data: Data, length: Double) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent(name); try data.write(to: url)
        let vault = VaultStore(root: root.appendingPathComponent("vault"), keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "2468"); try await vault.importFile(url, parent: nil)
        let item = try await vault.list(parent: nil)[0], reader = try await vault.reader(for: item.id)
        let entry = { (id: String) in ExplorerEntry(id: id, name: name, kind: .video, size: Int64(data.count), modified: Date()) }
        try await check(OpenFile(entry: entry("public " + name), url: url), vault, length, "public " + name)
        try await check(OpenFile(entry: entry("private " + name), reader: reader), vault, length, "private " + name)
        await vault.release(reader); await vault.lock()
    }

    private func check(_ file: OpenFile, _ vault: VaultStore, _ length: Double, _ label: String) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene), canvas = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        window.rootViewController = UIViewController(); window.rootViewController?.view.addSubview(canvas); window.isHidden = false
        let player = PlaybackController(file: file, state: .fresh, vault: vault)
        player.attach(host: canvas, fill: false)
        defer { player.stop(); window.isHidden = true }
        await player.start()
        XCTAssertTrue(player.usingVLC, label)
        // At once, before VLC has said anything.
        XCTAssertEqual(player.duration, length, accuracy: 0.5, label)
        guard await until({ player.seconds > 0.4 && player.videoSize.width > 0 && player.seekable }) else {
            return XCTFail("\(label) did not play: \(player.seconds) of \(player.duration), \(player.error ?? "no error")")
        }
        let began = player.seconds; try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(player.seconds - began, 1, accuracy: 0.6, label + " moves")
        XCTAssertEqual(player.duration, length, accuracy: 0.5, label)
        XCTAssertEqual(player.videoSize.width / player.videoSize.height, 16.0 / 9, accuracy: 0.03, label)

        for part in [0.6, 0.25, 0.5] {
            let target = player.duration * part
            player.go(to: target)
            try await goesOn(player, from: target, "\(label) to \(part)")
        }
        // A finger that wanders over the timeline and lifts.
        player.beginScrub()
        for step in 0..<40 { player.scrub(to: player.duration * (0.3 + 0.3 * sin(Double(step) / 6)), rate: 1); try await Task.sleep(for: .milliseconds(25)) }
        let lifted = player.duration * 0.4
        player.scrub(to: lifted, rate: 1); player.endScrub()
        try await goesOn(player, from: lifted, label + " after a drag")
        // Past the end, and from there to another place: it is there, still, and plays on when asked.
        player.go(to: player.duration - 0.8)
        let over = await until { player.transport.ended }
        XCTAssertTrue(over, label + " never ended")
        let back = player.duration * 0.25
        player.go(to: back); try await Task.sleep(for: .milliseconds(900))
        XCTAssertEqual(player.seconds, back, accuracy: 0.4, label + " from its end")
        player.play(); try await goesOn(player, from: back, label + " played from its end")
        // A to B, a few times over.
        player.setLoop(ABLoop(start: length * 0.4, end: length * 0.4 + 1.5)); player.go(to: length * 0.4)
        try await Task.sleep(for: .seconds(2))
        for _ in 0..<40 {
            XCTAssertTrue((length * 0.4 - 0.5...length * 0.4 + 2).contains(player.seconds), "\(label) left its loop: \(player.seconds)")
            try await Task.sleep(for: .milliseconds(100))
        }

        for side in [320.0, 0] {
            let picture = await VideoStill.image(of: file, asset: nil, at: length * 0.2, maxSide: side)
            let still = try XCTUnwrap(picture, label + " has no still")
            XCTAssertEqual(Double(still.width) / Double(still.height), 16.0 / 9, accuracy: 0.03, "\(label) still, \(still.width) × \(still.height)")
        }
    }

    /// It is there within a moment and plays on, never by way of the beginning.
    private func goesOn(_ player: PlaybackController, from target: Double, _ label: String) async throws {
        try await Task.sleep(for: .milliseconds(1300))
        var times: [Double] = []
        for _ in 0..<10 {
            times.append(player.seconds)
            if let vlc = player.vlc, let raw = vlc.time.value?.doubleValue { times.append(player.mediaTime(raw / 1000, player: vlc)) }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertTrue(times.allSatisfy { $0 > target - 0.6 && $0 < target + 3.5 }, "\(label): asked for \(target), was at \(times)")
        XCTAssertGreaterThan(player.seconds, target + 0.5, label + " stands still")
    }
    private func until(_ condition: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(20)
        while !condition() { guard Date() < end else { return false }; try? await Task.sleep(for: .milliseconds(30)) }
        return true
    }
}
