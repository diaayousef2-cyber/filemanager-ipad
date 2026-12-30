import SwiftUI
import UIKit
import XCTest
@testable import FileManager

@MainActor final class SearchStateLayoutTests: XCTestCase {
    /// Sample the actual rendered action, not an estimated text or icon height.
    /// The existing U-13 UI tour separately taps the action over a real keyboard.
    func testLongSearchAtLargeTypeKeepsItsActionInsideKeyboardSizedRoom() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        for (size, type, label) in [(CGSize(width: 320, height: 160), DynamicTypeSize.accessibility3, "Search Everywhere"),
                                    (CGSize(width: 380, height: 186), DynamicTypeSize.accessibility5, "Clear Search"),
                                    (CGSize(width: 440, height: 480), DynamicTypeSize.large, "Search Everywhere")] {
            let query = String(repeating: "Synthetic search over many words ", count: 18)
            let content = NoResults(query: query) {
                Button(label, systemImage: "magnifyingglass") {}.secondaryAction().background { Marker(.action) }
            }
            .frame(width: size.width, height: size.height)
            .background { Marker(.viewport) }
            .environment(\.dynamicTypeSize, type)
            .transaction { $0.disablesAnimations = true; $0.animation = nil }
            let window = UIWindow(windowScene: scene)
            let host = UIHostingController(rootView: content)
            window.rootViewController = host; window.isHidden = false
            defer { window.isHidden = true; window.rootViewController = nil }
            host.view.setNeedsLayout(); host.view.layoutIfNeeded()
            var viewport: CGRect?, action: CGRect?
            // SwiftUI mounts anonymous hosting views asynchronously on some runtimes.
            for _ in 0..<80 {
                let all = markers(in: host.view)
                viewport = all.first(where: { $0.role == .viewport && !$0.bounds.isEmpty }).map { $0.convert($0.bounds, to: window) }
                action = all.first(where: { $0.role == .action && !$0.bounds.isEmpty }).map { $0.convert($0.bounds, to: window) }
                if viewport != nil && action != nil { break }
                try await Task.sleep(for: .milliseconds(20)); host.view.layoutIfNeeded()
            }
            let room = try XCTUnwrap(viewport), target = try XCTUnwrap(action)
            XCTAssertEqual(room.width, size.width, accuracy: 1)
            XCTAssertEqual(room.height, size.height, accuracy: 1)
            XCTAssertGreaterThanOrEqual(target.height, Design.Size.touch - 1)
            XCTAssertTrue(room.insetBy(dx: -1, dy: -1).contains(target), "\(label), \(type): \(target) outside \(room)")
        }
    }

    private func markers(in view: UIView) -> [MarkView] {
        (view as? MarkView).map { [$0] } ?? view.subviews.flatMap { markers(in: $0) }
    }

    private enum Role { case viewport, action }
    private final class MarkView: UIView { var role = Role.viewport }
    private struct Marker: UIViewRepresentable {
        let role: Role
        init(_ role: Role) { self.role = role }
        func makeUIView(context: Context) -> MarkView {
            let result = MarkView(); result.role = role; result.isUserInteractionEnabled = false; return result
        }
        func updateUIView(_ uiView: MarkView, context: Context) {}
    }
}
