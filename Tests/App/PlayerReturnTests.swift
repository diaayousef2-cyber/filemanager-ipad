import Foundation
import XCTest
@testable import FileManager
import FileManagerCore

@MainActor final class PlayerReturnTests: XCTestCase {
    func testSystemPictureRestoresExactShelfItemAndRefusesCoveredOrObsoleteRequests() async throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let app = AppModel.testing(root); await app.start()
        let stage = app.stage; defer { stage.closeAll() }
        let path = "Projects/Return.mp4", url = try app.publicStore.fileURL(path)
        try await WorkspaceDebugFixture.makeVideo(url, frames: 12)
        let entry = ExplorerEntry(id: path, name: "Return.mp4", kind: .video, size: 0, modified: .distantPast, publicPath: path)
        let id = UUID()
        func open(_ window: UUID) async throws {
            let file = try await app.open(entry)
            XCTAssertTrue(stage.open(file, asPicture: true, id: window))
        }
        try await open(id)
        let item = try XCTUnwrap(stage.item(id))
        let restore = try XCTUnwrap(item.playback?.restorePictureInterface)
        stage.minimize(id)
        XCTAssertTrue(stage.state.window(id)?.mode.minimized == true)
        app.unlockPrompt = true
        XCTAssertFalse(restore()); XCTAssertTrue(stage.state.window(id)?.mode.minimized == true)
        app.unlockPrompt = false
        stage.setCovered(true, everything: true)
        XCTAssertFalse(restore()); XCTAssertTrue(stage.state.window(id)?.mode.minimized == true)
        stage.setCovered(false)
        XCTAssertTrue(restore()); XCTAssertTrue(stage.fullItem === item)
        stage.collapse()
        let other = UUID(); try await open(other); stage.expand(other)
        XCTAssertEqual(stage.fullItem?.id, other)
        XCTAssertTrue(restore()); XCTAssertTrue(stage.fullItem === item)
        stage.close(id)
        try await open(id) // Same window ID, different actual source/controller instance.
        XCTAssertFalse(restore()); XCTAssertFalse(stage.fullItem === item)
    }
}

@MainActor final class InspectorProgressTests: XCTestCase {
    func testBurstCoalescesAndTerminalStateCannotBeRevived() async throws {
        var received: [Double] = []
        let first = expectation(description: "latest percentage")
        let relay = ProgressRelay { value in received.append(value); first.fulfill() }
        // No actor suspension until all reports are queued.
        for n in 0...75 { relay.send(Double(n) / 100) }
        relay.send(0.25); relay.send(.infinity); relay.send(.nan)
        await fulfillment(of: [first], timeout: 2)
        XCTAssertEqual(received, [0.75])
        relay.send(1); relay.stop(); relay.send(1)
        // A marker queued after send ensures any already pending relay ran.
        await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
        XCTAssertEqual(received, [0.75])
    }
}
