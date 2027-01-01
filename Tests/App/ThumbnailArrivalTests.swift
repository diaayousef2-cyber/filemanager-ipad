import SwiftUI
import UIKit
import XCTest
import FileManagerCore
@testable import FileManager

/// A tile in view gets its picture also when the work for it is stopped under it, or memory is short.
@MainActor final class ThumbnailArrivalTests: XCTestCase {
    private var root: URL!
    override func setUp() async throws { root = FileManager.default.temporaryDirectory.appendingPathComponent("Arrival-" + UUID().uuidString) }
    override func tearDown() async throws { ThumbnailLoader.shared.purge(); try? FileManager.default.removeItem(at: root) }
    private func waitUntil(_ what: String, seconds: Double, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { XCTFail("Timed out: " + what); throw CancellationError() }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
    private func photo(_ model: AppModel, _ name: String) async throws -> ExplorerEntry {
        let data = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 600)).pngData { UIColor.red.setFill(); $0.fill(CGRect(x: 0, y: 0, width: 600, height: 600)) }
        let path = try await model.publicStore.save(data, named: name, in: "Projects")
        let listed = try await model.publicStore.list("Projects")
        return AppModel.entry(try XCTUnwrap(listed.first { $0.path == path }))
    }

    func testWorkStoppedUnderATileStartsAgainAndARealFailureDoesNot() async throws {
        let model = AppModel.testing(root), loader = ThumbnailLoader.shared; await model.start()
        for round in 0..<8 {
            let entry = try await photo(model, "Photo \(round).png")
            let token = loader.prefetch(entry, bucket: 256, model: model)
            let tile = Task { await loader.image(for: entry, bucket: 256, model: model) }
            for _ in 0..<round { await Task.yield() }
            if let token { loader.detach(token) }
            loader.purge()
            let image = await tile.value
            XCTAssertNotNil(image, "round \(round): nobody scrolled away, so the tile gets its picture")
        }
        let path = try await model.publicStore.save(Data([1, 2, 3]), named: "Broken.png", in: "Projects")
        let listed = try await model.publicStore.list("Projects"), broken = AppModel.entry(try XCTUnwrap(listed.first { $0.path == path }))
        let nothing = await loader.image(for: broken, bucket: 256, model: model)
        XCTAssertNil(nothing); XCTAssertNil(loader.prefetch(broken, bucket: 256, model: model), "what really failed is remembered")
    }

    func testATileThatComesIntoViewWhileMemoryIsShortShowsItsPicture() async throws {
        let model = AppModel.testing(root), loader = ThumbnailLoader.shared; await model.start()
        let entry = try await photo(model, "Short.png")
        loader.memoryWarning()
        XCTAssertTrue(ThumbnailPressure.shared.constrained)
        var style = TileStyle(); style.pictureSide = 200; style.session = model.presentationID
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene), window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: MediaTileImage(entry: entry, style: style, model: model).ignoresSafeArea().environment(\.scenePhase, .active))
        window.windowLevel = .alert + 1; window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        func red() -> Bool {
            var pixel = [UInt8](repeating: 0, count: 4)
            let format = UIGraphicsImageRendererFormat(); format.scale = 1
            // A corner, where the drawing that stands in for a picture has nothing.
            let picture = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1), format: format).image { _ in
                window.drawHierarchy(in: window.bounds.offsetBy(dx: -window.bounds.width / 4, dy: -window.bounds.height / 4), afterScreenUpdates: true)
            }
            guard let drawn = picture.cgImage, let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                                                       bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(drawn, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return pixel[0] > 200 && pixel[1] < 80 && pixel[2] < 80
        }
        try await waitUntil("the picture while memory is short", seconds: 12) { red() }
        XCTAssertTrue(ThumbnailPressure.shared.constrained, "it did not wait for the end of it")
        try await waitUntil("memory is free again", seconds: 30) { !ThumbnailPressure.shared.constrained }
        XCTAssertTrue(red(), "and it stays")
    }
}
