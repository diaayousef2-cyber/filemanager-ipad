import SwiftUI
import UIKit
import WebKit
import FileManagerCore

/// What a page's overlay button shows: the offer to join the next pages, or, once pages have joined,
/// the number of the last one (a tap opens it on its own). After the last page there is none. Its own object: only the buttons follow it.
enum BrowserPagingButton: Equatable {
    case offer
    /// `stuck`: the page after it did not come, or was something else (a sign-in).
    case joined(page: Int, address: URL, stuck: Bool)
}

@MainActor final class BrowserPagingOffers: ObservableObject {
    @Published private(set) var buttons: [UUID: BrowserPagingButton] = [:]

    /// The offer comes and goes with the page's lower tenth; a page number stays until the list ends.
    func offer(_ tab: UUID, _ shown: Bool) {
        if shown { if buttons[tab] == nil { buttons[tab] = .offer } }
        else if buttons[tab] == .offer { buttons[tab] = nil }
    }

    func joined(_ tab: UUID, page: Int, address: URL) {
        let button = BrowserPagingButton.joined(page: page, address: address, stuck: false)
        if buttons[tab] != button { buttons[tab] = button }
    }

    /// The number of the last page stays and turns red. False when no page has joined yet.
    func stuck(_ tab: UUID) -> Bool {
        guard case .joined(let page, let address, let already) = buttons[tab] else { return false }
        if !already { buttons[tab] = .joined(page: page, address: address, stuck: true) }
        return true
    }

    func clear(_ tab: UUID) { if buttons[tab] != nil { buttons[tab] = nil } }
}

extension BrowserModel {
    /// The page is in its lower tenth (or left it). In the overlay mode, the button shows when the page
    /// has a next page and the button was neither pressed nor hidden on it.
    func pagingLower(_ tab: UUID, _ lower: Bool) {
        guard lower, options(for: tab)?.paging == .overlay, let view = views[tab], let owner = documentStamp(for: tab) else { pagingOffers.offer(tab, false); return }
        view.callAsyncJavaScript("return globalThis.fmPagingOffer?.() ?? false", arguments: [:], in: nil, in: BrowserPagination.world) { [weak self, weak view] result in
            guard let self, let view, self.views[tab] === view, self.holds(owner), self.delegates[tab]?.pageIsLow == true else { return }
            self.pagingOffers.offer(tab, (try? result.get()) as? Bool == true && self.options(for: tab)?.paging == .overlay)
        }
    }

    /// A page joined the list: the button shows its number from now on.
    func pagingJoined(_ tab: UUID, page: Int, address: String) {
        guard page > 0, page < 100_000, let url = URL(string: address), Self.allowed(url), options(for: tab)?.paging != .off else { return }
        pagingOffers.joined(tab, page: page, address: url)
    }

    /// The website has no more pages: nothing is left to press for.
    func pagingEnded(_ tab: UUID) { pagingOffers.clear(tab) }
    /// The next page could not be put where it can be seen. The website's own links are as they were. `retry`: it did not
    /// even arrive, and the button may be pressed again. `address`: the button was pressed for this page, so it opens on its own.
    func pagingFailed(_ tab: UUID, retry: Bool = false, address: String? = nil) {
        guard options(for: tab)?.paging != .off, !pagingOffers.stuck(tab) else { return }
        if let address, let url = URL(string: address), Self.allowed(url) {
            pagingOffers.clear(tab)
            loadPage(url, in: tab)
            return
        }
        if retry { showBanner(tab, BrowserBanner(title: "The next page could not be loaded. Press the button again in a moment.", symbol: "arrow.down.to.line")); return }
        if pagingOffers.buttons[tab] == .offer { pagingOffers.clear(tab) }
        showBanner(tab, BrowserBanner(title: "The next page can’t be joined here. Use the page links of the website.", symbol: "arrow.down.to.line"))
    }

    /// Opens the last joined page on its own, as an ordinary page; it offers its own next pages again.
    func openJoinedPage(_ tab: UUID) {
        guard case .joined(_, let address, _) = pagingOffers.buttons[tab] else { return }
        pagingOffers.clear(tab)
        Haptics.tap()
        loadPage(address, in: tab)
    }

    /// The button was pressed: this page joins its next pages until it is loaded again.
    /// Keep the offer retryable if fetching fails. Only a page actually appended earns a number.
    func allowPaging(_ tab: UUID) {
        guard let view = views[tab], let owner = documentStamp(for: tab) else { return }
        Haptics.tap()
        view.callAsyncJavaScript("return (await globalThis.fmPagingAllow?.()) ?? false", arguments: [:], in: nil, in: BrowserPagination.world) { [weak self] result in
            guard let self, self.holds(owner) else { return }
            if (try? result.get() as? Bool) == true { self.pagingOffers.offer(tab, false) }
        }
    }

    /// No button on this page any more, until it is loaded again.
    func hidePaging(_ tab: UUID) {
        pagingOffers.clear(tab)
        views[tab]?.callAsyncJavaScript("globalThis.fmPagingHide?.()", arguments: [:], in: nil, in: BrowserPagination.world, completionHandler: nil)
    }

    /// The website's own choice from now on (Site Controls shows and changes it). Always also loads now.
    func choosePaging(_ mode: BrowserPagingMode, for tab: UUID) {
        guard let key = pagingSite(tab) else { return }
        changeSite(key, privately: incognitoSession(containing: tab)) { $0.paging = mode }
        if mode == .automatic {
            pagingOffers.offer(tab, false)
            views[tab]?.callAsyncJavaScript("return (await globalThis.fmNextPage?.()) ?? false", arguments: [:], in: nil, in: BrowserPagination.world, completionHandler: nil)
        } else { hidePaging(tab) }
    }

    func pagingSite(_ tab: UUID) -> String? { siteKey(for: views[tab]?.url ?? pageURL(tab)) }

}

/// The overlay button: small, round and see-through, over the lower part of its page. A tap joins the
/// next pages; once they join it shows the last one's number, and a tap opens that page. Held still it
/// lists Hide, Always and Never; dragged it moves to either side.
struct PagingBubble: View {
    static let size: CGFloat = 48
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
            if let button = offers.buttons[tab] {
                bubble(page: Self.page(of: button), stuck: Self.stuck(button), size: proxy.size)
            }
        }
        .motion(Design.Motion.lift, value: offers.buttons[tab] != nil)
    }

    private static func page(of button: BrowserPagingButton) -> Int? {
        switch button {
        case .joined(let page, _, _): page
        case .offer: nil
        }
    }
    private static func stuck(_ button: BrowserPagingButton) -> Bool { if case .joined(_, _, true) = button { true } else { false } }

    private func tap(_ page: Int?) { if page == nil { model.allowPaging(tab) } else { model.openJoinedPage(tab) } }

    private func choose(_ choice: PagingBubbleTouch.Choice) {
        switch choice {
        case .again: model.allowPaging(tab)
        case .hide: model.hidePaging(tab)
        case .always: model.choosePaging(.automatic, for: tab)
        case .never: model.choosePaging(.off, for: tab)
        }
    }

    private func bubble(page: Int?, stuck: Bool, size: CGSize) -> some View {
        let rest = center(in: size)
        let touch = PagingBubbleTouch(site: model.pagingSite(tab), stuck: stuck, tap: { tap(page) }, choose: choose, pan: { phase in pan(phase, size: size) })
        return PagingBubbleFace(page: page, stuck: stuck, dragging: dragging)
            .overlay { touch }
            .position(x: rest.x + drag.width, y: rest.y + drag.height)
            .arrives(scale: 0.4, anchor: UnitPoint(x: rest.x / max(1, size.width), y: rest.y / max(1, size.height)))
            .modifier(PagingBubbleAccessibility(page: page, stuck: stuck, tap: { tap(page) }, choose: choose))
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
    /// The last joined page's number, or nil for the offer.
    let page: Int?
    /// The page after it did not come.
    let stuck: Bool
    let dragging: Bool
    /// The offer hops once as it comes.
    @State private var noticed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if let page {
                Text(page, format: .number.grouping(.never))
                    .font(.system(size: page < 100 ? 18 : page < 1_000 ? 15 : 12, weight: .bold, design: .rounded)).monospacedDigit()
                    .minimumScaleFactor(0.6).lineLimit(1)
                    .contentTransition(.numericText(value: Double(page)))
            } else {
                Image(systemName: "arrow.down.to.line").font(.system(size: 17, weight: .semibold)).symbolEffect(.bounce.down, value: noticed).onAppear { noticed = true }
            }
        }
            .foregroundStyle(stuck ? Color.white : Color.primary)
            .padding(.horizontal, 6)
            .motion(Design.Motion.quick, value: page)
            .frame(width: PagingBubble.size, height: PagingBubble.size)
            .background { Circle().fill(Design.danger).opacity(stuck ? 1 : 0) }
            .floatingGlass(in: Circle())
            .motion(Design.Motion.quick, value: stuck)
            .elevation(dragging ? .lifted : .flat)
            .scaleEffect(dragging && !reduceMotion ? 1.12 : 1)
    }
}

/// The button's touches, in UIKit so a tap, a still hold (the system's menu) and a drag never mix:
/// the drag starts only once the finger moves, and a moving finger never opens the menu.
private struct PagingBubbleTouch: UIViewRepresentable {
    enum Choice { case again, hide, always, never }
    enum Pan { case moved(CGSize), ended(CGSize, speed: CGSize) }
    let site: String?
    let stuck: Bool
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
        private var shownSite: String??, shownStuck = false

        init(surface: PagingBubbleTouch) { self.surface = surface }

        /// The menu changes only with the website it names, and once a page did not come.
        func update(_ button: UIButton) {
            guard shownSite != .some(surface.site) || shownStuck != surface.stuck else { return }
            shownSite = .some(surface.site); shownStuck = surface.stuck
            let site = surface.site
            let choose: (Choice) -> UIAction = { [weak self] choice in
                let (title, symbol): (String, String) = switch choice {
                case .again: ("Try the Next Page Again", "arrow.clockwise")
                case .hide: ("Hide", "eye.slash")
                case .always: ("Always Load Next Page", "arrow.down.to.line")
                case .never: ("Never Load Next Page", "nosign")
                }
                let action = UIAction(title: title, image: UIImage(systemName: symbol)) { [weak self] _ in
                    // UIKit may retain the visible menu while SwiftUI switches the page underneath.
                    guard let self, self.surface.site == site else { return }
                    self.surface.choose(choice)
                }
                switch choice {
                case .again: action.subtitle = "It did not load, or the website asked for something else"
                case .hide: action.subtitle = "Until this page is loaded again"
                case .always, .never: if let site { action.subtitle = "On \(site) · Site Controls can change it" }
                }
                return action
            }
            button.menu = UIMenu(title: site ?? "", children: (surface.stuck ? [choose(.again)] : []) + [choose(.hide), UIMenu(options: .displayInline, children: [choose(.always), choose(.never)])])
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

/// The overlay button for VoiceOver: what a tap does now, and the held button's choices as actions.
private struct PagingBubbleAccessibility: ViewModifier {
    let page: Int?
    let stuck: Bool
    let tap: () -> Void
    let choose: (PagingBubbleTouch.Choice) -> Void

    func body(content: Content) -> some View {
        content
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(page.map { "Open page \($0)" } ?? "Load next pages")
            .accessibilityHint(page == nil ? "Joins the next pages of this list while you scroll" : "Opens the last page that joined, on its own")
            .accessibilityValue(stuck ? "The next page could not be loaded" : "")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { tap() }
            .accessibilityActions { if stuck { Button("Try the Next Page Again") { choose(.again) } } }
            .accessibilityAction(named: "Hide") { choose(.hide) }
            .accessibilityAction(named: "Always load next pages on this website") { choose(.always) }
            .accessibilityAction(named: "Never load next pages on this website") { choose(.never) }
            .accessibilityIdentifier("browser.pagingBubble")
    }
}
