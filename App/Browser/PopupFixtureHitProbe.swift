#if DEBUG && targetEnvironment(simulator)
import SwiftUI
import WebKit

/// Read-only evidence for one real XCUI round trip on the synthetic local site. Separate from
/// the WKWebView's AX subtree: never turns a web element into a button or synthesizes a touch.
struct PopupFixtureHitProbe: UIViewRepresentable {
    static let enabled = ProcessInfo.processInfo.arguments.contains("--popup-return-hit-probe")
    let web: WKWebView
    func makeUIView(context: Context) -> Readout { Readout() }
    func updateUIView(_ view: Readout, context: Context) { view.observe(web) }

    final class Readout: UIView {
        private weak var web: WKWebView?
        private var reading = false
        private var inspecting = false
        private var points: [[NSNumber]]?
        private var generation = 0
        private static let fixture = "http://127.0.0.1:8765/browser-controls/first"

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            isAccessibilityElement = true
            accessibilityIdentifier = "browser.fixtureHitEvidence"
            accessibilityLabel = "Popup fixture hit evidence"
            accessibilityTraits = .staticText
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

        func observe(_ view: WKWebView) {
            if web !== view { web = view; reset() }
        }
        override func didMoveToWindow() { super.didMoveToWindow(); reset() }
        private func reset() { generation += 1; points = nil; reading = false }

        override var accessibilityValue: String? {
            get {
                guard let web, web.url?.absoluteString == Self.fixture,
                      let window = web.window, self.window === window else { return "not the mounted fixture" }
                guard !inspecting else { return "sampling" }; inspecting = true
                defer { inspecting = false }
                guard let points else {
                    if !reading {
                        reading = true
                        let current = generation
                        web.callAsyncJavaScript("""
                            if (location.href !== 'http://127.0.0.1:8765/browser-controls/first' || document.readyState !== 'complete') return null;
                            return ['one', 'two'].map(n => {
                                const a = document.querySelector('a[href="/browser-shield/first-hop?nonce=' + n + '"]');
                                if (!a) return [];
                                const r = a.getBoundingClientRect(), x = r.left + r.width/2, y = r.top + r.height/2;
                                return [x, y, scrollX, scrollY, visualViewport?.scale ?? 1,
                                        document.elementFromPoint(x, y)?.closest('a') === a ? 1 : 0];
                            });
                            """, arguments: [:], in: nil, in: .defaultClient) { [weak self, weak web] result in
                            guard let self, let web, self.web === web, current == self.generation else { return }
                            self.reading = false
                            guard web.url?.absoluteString == Self.fixture, case let .success(value) = result,
                                  let rows = value as? [[NSNumber]], rows.count == 2, rows.allSatisfy({ $0.count == 6 }) else { return }
                            self.points = rows
                        }
                    }
                    return "waiting for fixture layout"
                }
                let scroll = web.scrollView, zoom = scroll.zoomScale * web.pageZoom
                func hit(_ point: CGPoint, in target: UIWindow) -> String {
                    guard let leaf = target.hitTest(point, with: nil) else { return "none" }
                    var chain = [String](), view: UIView? = leaf
                    while let next = view, chain.count < 5 {
                        chain.append(String(describing: type(of: next))); view = next.superview
                    }
                    return (leaf === web || leaf.isDescendant(of: web) ? "inWeb:" : "outsideWeb:") + chain.joined(separator: "<")
                }
                let rows = points.enumerated().map { index, p in
                    // CSS document -> scroll-content points -> window. Cross-check this projection
                    // against the element frame captured independently by XCTest before classifying a hit.
                    let content = CGPoint(x: (p[0].doubleValue + p[2].doubleValue) * zoom, y: (p[1].doubleValue + p[3].doubleValue) * zoom)
                    let point = scroll.convert(content, to: window)
                    let screen = window.windowScene.map { window.convert(point, to: $0.screen.coordinateSpace) } ?? point
                    let above = (window.windowScene?.windows ?? []).compactMap { other -> String? in
                        guard other.windowLevel.rawValue > window.windowLevel.rawValue, !other.isHidden, other.isUserInteractionEnabled else { return nil }
                        let value = hit(scroll.convert(content, to: other), in: other)
                        return value == "none" ? nil : value
                    }
                    return "link\(index+1): domCenter=(\(p[0]),\(p[1])) domHit=\(p[5]) visualScale=\(p[4]) projectedScreenPoint=\(screen) hit=\(hit(point, in: window)) above=\(above)"
                }
                return "native: web=\(web.convert(web.bounds, to: window)) view=\(window.bounds) scrollOffset=\(scroll.contentOffset) inset=\(scroll.adjustedContentInset) zoom=\(zoom); " + rows.joined(separator: "; ")
            }
            set { super.accessibilityValue = newValue }
        }
    }
}
#endif
