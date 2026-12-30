import SwiftUI
import UIKit
import XCTest
import FileManagerCore
@testable import FileManager

/// Real UIKit rendering of the first nonempty listing, including the placeholder-section
/// replacement that can happen while SwiftUI is already showing the explorer's title.
/// Every model owns an independent scratch directory; no device files or production hooks.
@MainActor final class ExplorerFirstListingDiagnosticsTests: XCTestCase {
    func testNativeGroupedFirstListingReplacesPlaceholderAndRendersCells() async throws {
        try await firstListing(grouped: true, hosted: false)
    }
    func testNativeUngroupedFirstListingReplacesPlaceholderAndRendersCells() async throws {
        try await firstListing(grouped: false, hosted: false)
    }
    func testRootViewGroupedFirstListingReplacesPlaceholderAndRendersCells() async throws {
        try await firstListing(grouped: true, hosted: true)
    }
    func testRootViewUngroupedFirstListingReplacesPlaceholderAndRendersCells() async throws {
        try await firstListing(grouped: false, hosted: true)
    }

    private func firstListing(grouped: Bool, hosted: Bool) async throws {
        continueAfterFailure = false
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("first-listing-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let model = AppModel.testing(root)
        let priorGroup = model.groupByKind, priorLayout = model.layout
        defer {
            model.groupByKind = priorGroup; model.layout = priorLayout
            try? FileManager.default.removeItem(at: root)
        }
        model.groupByKind = grouped; model.layout = .grid
        await model.start(); model.openStandardFolder("Projects"); try await model.settled()
        XCTAssertEqual(model.listing.context, model.listingContext)
        XCTAssertTrue(model.visible.isEmpty, "scratch folder must really start empty")
        XCTAssertEqual(model.display.grouped, grouped)
        let empty = model.listing
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first { $0.activationState == .foregroundActive } as? UIWindowScene
                                  ?? UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let previousKey = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 1210, height: 834)
        let native: ExplorerCoordinator?
        if hosted {
            native = nil
            window.rootViewController = UIHostingController(rootView: RootView()
                .environmentObject(model).environment(\.corners, model.corners))
        } else {
            let coordinator = ExplorerCoordinator(model: model)
            native = coordinator
            let view = coordinator.makeView(), controller = UIViewController()
            controller.view = view; window.rootViewController = controller
        }
        defer { native?.tearDown(); window.isHidden = true; window.rootViewController = nil; previousKey?.makeKey() }
        window.makeKeyAndVisible(); window.layoutIfNeeded()
        if let native { native.update(state(model)); window.layoutIfNeeded() }
        let collection = try await findCollection(in: window)
        let coordinator = try XCTUnwrap(collection.coordinator)
        try await waitForEmptyArrival(coordinator, revision: empty.revision)
        // A real, visible UIKit collection initially has just its title's placeholder section.
        XCTAssertEqual(coordinator.shown.map.sections.map(\.id), [""])
        XCTAssertEqual(collection.numberOfSections, 1)
        XCTAssertEqual(collection.numberOfItems(inSection: 0), 0)
        attachState("empty before publication", model: model, coordinator: coordinator, window: window)

        // External creation of eight real subfolders is one publication at this context;
        // no substitute data source and no synthetic coordinator map.
        let expected = Set((1...8).map { "Folder \($0)" })
        let folder = model.publicStore.root.appendingPathComponent("Projects", isDirectory: true)
        for name in expected.sorted() {
            try FileManager.default.createDirectory(at: folder.appendingPathComponent(name, isDirectory: true), withIntermediateDirectories: false)
        }
        await model.refresh(); try await model.settled()
        XCTAssertEqual(Set(model.visible.map(\.name)), expected)
        XCTAssertEqual(model.visible.count, 8)
        XCTAssertEqual(model.listing.context, empty.context)
        let published = try XCTUnwrap(model.listing.step, "expected real placeholder-replacement update")
        XCTAssertEqual(published.from, empty.revision, "unexpected intervening arrangement")
        XCTAssertEqual(published.change.removedSections, [0])
        XCTAssertEqual(published.change.insertedSections, [0])
        if let native { native.update(state(model)) }

        // Let the natural window run loop render; no forced reload, layout invalidation, rotation,
        // touching, or post-publication layoutIfNeeded that might hide the reported failure.
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            let cells = collection.visibleCells
            if coordinator.shown.listing.revision == model.listing.revision, !cells.isEmpty,
               cells.allSatisfy({ $0.alpha > 0.9 }) { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        attachState("eight folders after publication", model: model, coordinator: coordinator, window: window)
        XCTAssertEqual(coordinator.shown.listing.revision, model.listing.revision, "coordinator never received current arrangement")
        XCTAssertEqual(coordinator.shown.map.rows, 8, "coordinator map lost real folders")
        XCTAssertEqual(collection.numberOfSections, coordinator.shown.map.sections.count)
        XCTAssertEqual(collection.numberOfSections, 1)
        XCTAssertEqual(coordinator.collectionView(collection, numberOfItemsInSection: 0), 8, "data source map must count real rows")
        XCTAssertEqual(collection.numberOfItems(inSection: 0), 8, "UIKit has stale item counts")
        XCTAssertGreaterThan(collection.bounds.width, 100); XCTAssertGreaterThan(collection.bounds.height, 100)
        XCTAssertFalse(collection.isHidden); XCTAssertFalse(coordinator.container.isHidden)
        let visible = collection.visibleCells.compactMap { ($0 as? ExplorerTileCell)?.shown?.entry.name }
        XCTAssertFalse(visible.isEmpty, "eight listed folders but no actually rendered native cells")
        XCTAssertTrue(Set(visible).isSubset(of: expected), "wrong folders rendered")
        for row in 0..<8 {
            let index = IndexPath(item: row, section: 0)
            let attributes = try XCTUnwrap(collection.collectionViewLayout.layoutAttributesForItem(at: index), "missing actual layout attributes for \(index)")
            XCTAssertGreaterThan(attributes.frame.width, 1); XCTAssertGreaterThan(attributes.frame.height, 1)
            XCTAssertTrue(attributes.frame.minX.isFinite && attributes.frame.minY.isFinite)
        }
        for cell in collection.visibleCells {
            let rect = cell.convert(cell.bounds, to: collection)
            XCTAssertTrue(collection.bounds.intersects(rect)); XCTAssertGreaterThan(cell.alpha, 0.9)
        }
    }

    private func state(_ model: AppModel) -> ExplorerCollectionState {
        let display = model.display
        var state = ExplorerCollectionState()
        state.context = model.listingContext; state.listing = model.listing
        state.layout = display.layout; state.gallery = display.grouped; state.largeVideos = display.largeVideos
        state.collapsed = model.collapsedSections; state.style.tileSize = display.tileSize
        state.style.hideNames = display.hideNames; state.style.showExtensions = display.showExtensions
        state.style.session = model.presentationID; state.style.rootName = model.rootName
        state.depth = model.source.path.count; state.trail = model.breadcrumbs.map(\.id)
        return state
    }
    private func findCollection(in window: UIWindow) async throws -> ExplorerUICollectionView {
        func find(_ view: UIView) -> ExplorerUICollectionView? {
            if let collection = view as? ExplorerUICollectionView, collection.window === window { return collection }
            for child in view.subviews { if let collection = find(child) { return collection } }
            return nil
        }
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if let result = find(window) { return result }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw NSError(domain: "ExplorerFirstListingDiagnostics", code: 1, userInfo: [NSLocalizedDescriptionKey: "native explorer host was never attached to the real window"])
    }
    private func waitForEmptyArrival(_ coordinator: ExplorerCoordinator, revision: Int) async throws {
        let deadline = Date().addingTimeInterval(8)
        while (!coordinator.shown.arrived || coordinator.shown.listing.revision != revision), Date() < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertTrue(coordinator.shown.arrived)
        XCTAssertEqual(coordinator.shown.listing.revision, revision)
    }
    private func attachState(_ name: String, model: AppModel, coordinator: ExplorerCoordinator, window: UIWindow) {
        let collection = coordinator.collectionView!
        let dataCounts = coordinator.shown.map.sections.indices.map { coordinator.collectionView(collection, numberOfItemsInSection: $0) }
        let uiCounts = (0..<collection.numberOfSections).map { collection.numberOfItems(inSection: $0) }
        let visible = collection.indexPathsForVisibleItems.map { "\($0.section):\($0.item)" }
        let message = """
        model count \(model.visible.count) revision \(model.listing.revision) context \(model.listingContext)
        shown arrived \(coordinator.shown.arrived) count \(coordinator.shown.listing.items.count) revision \(coordinator.shown.listing.revision) sections \(coordinator.shown.map.sections.map(\.id)) map rows \(coordinator.shown.map.rows)
        data source counts \(dataCounts) UIKit counts \(uiCounts) visible paths \(visible)
        collection frame \(collection.frame) bounds \(collection.bounds) content size \(collection.contentSize) offset \(collection.contentOffset)
        collection hidden \(collection.isHidden) alpha \(collection.alpha) container hidden \(coordinator.container.isHidden) alpha \(coordinator.container.alpha)
        """
        let text = XCTAttachment(string: message); text.name = name + " - native state"; text.lifetime = .keepAlways; add(text)
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            _ = window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
        }
        let photo = XCTAttachment(image: image); photo.name = name + " - rendered window"; photo.lifetime = .keepAlways; add(photo)
    }
}