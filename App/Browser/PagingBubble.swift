import SwiftUI
import UIKit
import WebKit
import FileManagerCore

/// Tabs whose page offers its next page with the overlay button. Its own object: only the buttons
/// follow it, never the rest of the browser.
@MainActor final class BrowserPagingOffers: ObservableObject {
    @Published private(set) var tabs: Set<UUID> = []

    func set(_ tab: UUID, _ shown: Bool) {
        guard tabs.contains(tab) != shown else { return }
        if shown { tabs.insert(tab) } else { tabs.remove(tab) }
    }
}

extension BrowserModel {
    /// The page is in its lower tenth (or left it). In the overlay mode, the button shows when the page
    /// has a next page and the button was neither pressed nor hidden on it.
    func pagingLower(_ tab: UUID, _ lower: Bool) {
        guard lower, options(for: tab)?.paging == .overlay, let view = views[tab] else { pagingOffers.set(tab, false); return }
        view.callAsyncJavaScript("return globalThis.fmPagingOffer?.() ?? false", arguments: [:], in: nil, in: BrowserPagination.world) { [weak self, weak view] result in
            guard let self, let view, self.views[tab] === view, self.delegates[tab]?.pageIsLow == true else { return }
            self.pagingOffers.set(tab, (try? result.get()) as? Bool == true && self.options(for: tab)?.paging == .overlay)
        }
    }

    /// The button was pressed: this page joins its next pages until it is loaded again.
    func allowPaging(_ tab: UUID) {
        pagingOffers.set(tab, false)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        views[tab]?.callAsyncJavaScript("return (await globalThis.fmPagingAllow?.()) ?? false", arguments: [:], in: nil, in: BrowserPagination.world, completionHandler: nil)
    }

    /// No button on this page any more, until it is loaded again.
    func hidePaging(_ tab: UUID) {
        pagingOffers.set(tab, false)
        views[tab]?.callAsyncJavaScript("globalThis.fmPagingHide?.()", arguments: [:], in: nil, in: BrowserPagination.world, completionHandler: nil)
    }

    /// The website's own choice from now on (Site Controls shows and changes it). Always also loads now.
    func choosePaging(_ mode: BrowserPagingMode, for tab: UUID) {
        guard let key = pagingSite(tab) else { return }
        changeSite(key, privately: incognitoSession(containing: tab)) { $0.paging = mode }
        if mode == .automatic {
            pagingOffers.set(tab, false)
            views[tab]?.callAsyncJavaScript("return (await globalThis.fmNextPage?.()) ?? false", arguments: [:], in: nil, in: BrowserPagination.world, completionHandler: nil)
        } else { hidePaging(tab) }
    }

    func pagingSite(_ tab: UUID) -> String? { siteKey(for: views[tab]?.url ?? pageURL(tab)) }
}

/// The overlay button: small, round and see-through, over the lower part of its page. A tap joins the
/// next pages; held still it lists Hide, Always and Never; dragged it moves to either side.
struct PagingBubble: View {
    static let size: CGFloat = 46
    @ObservedObject var offers: BrowserPagingOffers
    let model: BrowserModel
    let tab: UUID
    /// Room the bars take above the page.
    var topInset: CGFloat = 0
    /// Which side (0 left, 1 right) and how far down (0…1 of the free height), shared by every page.
    @AppStorage("browser.pagingBubble.side") private var side = 1.0
    @AppStorage("browser.pagingBubble.height") private var height = 0.78
    @State private var drag = CGSize.zero
    @State private var dragging = false

    var body: some View {
        GeometryReader { proxy in
            if offers.tabs.contains(tab) {
                let rest = center(in: proxy.size)
                PagingBubbleFace(dragging: dragging)
                    .overlay {
                        PagingBubbleTouch(site: model.pagingSite(tab),
                                          tap: { model.allowPaging(tab) },
                                          choose: { choice in
                                              switch choice {
                                              case .hide: model.hidePaging(tab)
                                              case .always: model.choosePaging(.automatic, for: tab)
                                              case .never: model.choosePaging(.off, for: tab)
                                              }
                                          },
                                          pan: { phase in pan(phase, size: proxy.size) })
                    }
                    .position(x: rest.x + drag.width, y: rest.y + drag.height)
                    .transition(.scale(scale: 0.4).combined(with: .opacity))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Load next pages")
                    .accessibilityHint("Joins the next pages of this list while you scroll")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { model.allowPaging(tab) }
                    .accessibilityAction(named: "Hide") { model.hidePaging(tab) }
                    .accessibilityAction(named: "Always load next pages on this website") { model.choosePaging(.automatic, for: tab) }
                    .accessibilityAction(named: "Never load next pages on this website") { model.choosePaging(.off, for: tab) }
                    .accessibilityIdentifier("browser.pagingBubble")
            }
        }
        .motion(Design.Motion.lift, value: offers.tabs.contains(tab))
    }

    private func bounds(_ size: CGSize) -> (x: ClosedRange<CGFloat>, y: ClosedRange<CGFloat>) {
        let half = Self.size / 2, margin: CGFloat = 14
        let top = topInset + margin + half, bottom = max(top, size.height - margin - half)
        return ((margin + half)...max(margin + half, size.width - margin - half), top...bottom)
    }

    private func center(in size: CGSize) -> CGPoint {
        let area = bounds(size)
        let x = side < 0.5 ? area.x.lowerBound : area.x.upperBound
        return CGPoint(x: x, y: area.y.lowerBound + (area.y.upperBound - area.y.lowerBound) * min(1, max(0, height)))
    }

    private func pan(_ phase: PagingBubbleTouch.Pan, size: CGSize) {
        switch phase {
        case .moved(let way):
            if !dragging { Design.Motion.run(Design.Motion.quick) { dragging = true } }
            drag = way
        case .ended(let way, let speed):
            let area = bounds(size), start = center(in: size)
            // A flick carries it on a little, as a thrown thing would.
            let x = start.x + way.width + speed.width * 0.12, y = min(area.y.upperBound, max(area.y.lowerBound, start.y + way.height + speed.height * 0.08))
            let span = area.y.upperBound - area.y.lowerBound
            Design.Motion.run(Design.Motion.lift) {
                drag = .zero; dragging = false
                // Saved once, when it is let go.
                side = x < size.width / 2 ? 0 : 1
                height = span > 0 ? Double((y - area.y.lowerBound) / span) : 0.78
            }
        }
    }
}

private struct PagingBubbleFace: View {
    let dragging: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: "arrow.down.to.line")
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(Design.accent)
            .frame(width: PagingBubble.size, height: PagingBubble.size)
            .background(.ultraThinMaterial.opacity(0.92), in: Circle())
            .overlay { Circle().strokeBorder(Color.primary.opacity(0.12)).allowsHitTesting(false) }
            .shadow(color: .black.opacity(dragging ? 0.28 : 0.16), radius: dragging ? 14 : 8, y: dragging ? 7 : 3)
            .scaleEffect(dragging && !reduceMotion ? 1.12 : 1)
            .opacity(dragging ? 1 : 0.9)
    }
}

/// The button's touches, in UIKit so a tap, a still hold (the system's menu) and a drag never mix:
/// the drag starts only once the finger moves, and a moving finger never opens the menu.
private struct PagingBubbleTouch: UIViewRepresentable {
    enum Choice { case hide, always, never }
    enum Pan { case moved(CGSize), ended(CGSize, speed: CGSize) }
    let site: String?
    let tap: () -> Void
    let choose: (Choice) -> Void
    let pan: (Pan) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(surface: self) }

    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type: .custom)
        button.isAccessibilityElement = false
        button.showsMenuAsPrimaryAction = false
        button.addAction(UIAction { [weak coordinator = context.coordinator] _ in coordinator?.surface.tap() }, for: .primaryActionTriggered)
        let drag = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.panned(_:)))
        button.addGestureRecognizer(drag)
        context.coordinator.update(button)
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {
        context.coordinator.surface = self
        context.coordinator.update(button)
    }

    @MainActor final class Coordinator: NSObject {
        var surface: PagingBubbleTouch
        private var shownSite: String??

        init(surface: PagingBubbleTouch) { self.surface = surface }

        /// The menu changes only with the website it names.
        func update(_ button: UIButton) {
            guard shownSite != .some(surface.site) else { return }
            shownSite = .some(surface.site)
            let site = surface.site
            let choose: (Choice) -> UIAction = { [weak self] choice in
                let (title, symbol): (String, String) = switch choice {
                case .hide: ("Hide", "eye.slash")
                case .always: ("Always Load Next Page", "arrow.down.to.line")
                case .never: ("Never Load Next Page", "nosign")
                }
                let action = UIAction(title: title, image: UIImage(systemName: symbol)) { _ in self?.surface.choose(choice) }
                if choice != .hide, let site { action.subtitle = "On \(site) · Site Controls can change it" }
                if choice == .hide { action.subtitle = "Until this page is loaded again" }
                return action
            }
            button.menu = UIMenu(title: site ?? "", children: [choose(.hide), UIMenu(options: .displayInline, children: [choose(.always), choose(.never)])])
        }

        @objc func panned(_ gesture: UIPanGestureRecognizer) {
            // In the browser's space, which stays put while the button moves (the window's can be turned
            // against the interface in LiveContainer).
            let space: UIView? = gesture.view.flatMap { view in BrowserTouchSpace.space(of: view).map { $0 as UIView } ?? view.superview }
            let way = gesture.translation(in: space), speed = gesture.velocity(in: space)
            switch gesture.state {
            case .began, .changed: surface.pan(.moved(CGSize(width: way.x, height: way.y)))
            case .ended: surface.pan(.ended(CGSize(width: way.x, height: way.y), speed: CGSize(width: speed.x, height: speed.y)))
            case .cancelled, .failed: surface.pan(.ended(.zero, speed: .zero))
            default: break
            }
        }
    }
}
