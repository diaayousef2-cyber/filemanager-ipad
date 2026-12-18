import SwiftUI
import UIKit
import WebKit
import FileManagerCore

/// What a page's overlay button shows: the offer to join the next pages, or, once pages have joined,
/// the number of the last one (a tap opens it on its own). Its own object: only the buttons follow it.
enum BrowserPagingButton: Equatable {
    case offer
    case joined(page: Int, address: URL)
}

@MainActor final class BrowserPagingOffers: ObservableObject {
    @Published private(set) var buttons: [UUID: BrowserPagingButton] = [:]

    /// The offer comes and goes with the page's lower tenth; a page number stays.
    func offer(_ tab: UUID, _ shown: Bool) {
        if shown { if buttons[tab] == nil { buttons[tab] = .offer } }
        else if buttons[tab] == .offer { buttons[tab] = nil }
    }

    func joined(_ tab: UUID, page: Int, address: URL) {
        let button = BrowserPagingButton.joined(page: page, address: address)
        if buttons[tab] != button { buttons[tab] = button }
    }

    func clear(_ tab: UUID) { if buttons[tab] != nil { buttons[tab] = nil } }
}

extension BrowserModel {
    /// The page is in its lower tenth (or left it). In the overlay mode, the button shows when the page
    /// has a next page and the button was neither pressed nor hidden on it.
    func pagingLower(_ tab: UUID, _ lower: Bool) {
        guard lower, options(for: tab)?.paging == .overlay, let view = views[tab] else { pagingOffers.offer(tab, false); return }
        view.callAsyncJavaScript("return globalThis.fmPagingOffer?.() ?? false", arguments: [:], in: nil, in: BrowserPagination.world) { [weak self, weak view] result in
            guard let self, let view, self.views[tab] === view, self.delegates[tab]?.pageIsLow == true else { return }
            self.pagingOffers.offer(tab, (try? result.get()) as? Bool == true && self.options(for: tab)?.paging == .overlay)
        }
    }

    /// A page joined the list: the button shows its number from now on.
    func pagingJoined(_ tab: UUID, page: Int, address: String) {
        guard page > 0, page < 100_000, let url = URL(string: address), Self.allowed(url), options(for: tab)?.paging != .off else { return }
        pagingOffers.joined(tab, page: page, address: url)
    }

    /// Opens the last joined page on its own, as an ordinary page; it offers its own next pages again.
    func openJoinedPage(_ tab: UUID) {
        guard case .joined(_, let address) = pagingOffers.buttons[tab] else { return }
        pagingOffers.clear(tab)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        loadPage(address, in: tab)
    }

    /// The button was pressed: this page joins its next pages until it is loaded again.
    /// The page tells the number of the page it is fetching at once, so the button turns into that number
    /// without going away; a page whose own button loads more (no number) lets the button go when done.
    func allowPaging(_ tab: UUID) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        views[tab]?.callAsyncJavaScript("return (await globalThis.fmPagingAllow?.()) ?? false", arguments: [:], in: nil, in: BrowserPagination.world) { [weak self] _ in
            self?.pagingOffers.offer(tab, false)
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

    /// Copies what the page's joined pages did (addresses, pictures found and filled, how they load now).
    func copyPagingReport(_ tab: UUID) {
        guard let view = views[tab] else { return }
        view.callAsyncJavaScript("return globalThis.fmPagingReport?.() ?? null", arguments: [:], in: nil, in: BrowserPagination.world) { [weak self] result in
            guard let self else { return }
            if let report = (try? result.get()) as? String {
                UIPasteboard.general.string = report
                self.showBanner(tab, BrowserBanner(title: "Paging report copied. Paste it where you want to share it.", symbol: "stethoscope"))
            } else {
                self.showBanner(tab, BrowserBanner(title: "This page has no paging report yet.", symbol: "stethoscope"))
            }
        }
    }
}

/// The overlay button: small, round and see-through, over the lower part of its page. A tap joins the
/// next pages; once they join it shows the last one's number, and a tap opens that page. Held still it
/// lists Hide, Always and Never; dragged it moves to either side.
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
            if let button = offers.buttons[tab] {
                bubble(page: Self.page(of: button), size: proxy.size)
            }
        }
        .motion(Design.Motion.lift, value: offers.buttons[tab] != nil)
    }

    private static func page(of button: BrowserPagingButton) -> Int? {
        switch button {
        case .joined(let page, _): page
        case .offer: nil
        }
    }

    private func tap(_ page: Int?) { if page == nil { model.allowPaging(tab) } else { model.openJoinedPage(tab) } }

    private func choose(_ choice: PagingBubbleTouch.Choice) {
        switch choice {
        case .hide: model.hidePaging(tab)
        case .always: model.choosePaging(.automatic, for: tab)
        case .never: model.choosePaging(.off, for: tab)
        case .report: model.copyPagingReport(tab)
        }
    }

    private func bubble(page: Int?, size: CGSize) -> some View {
        let rest = center(in: size)
        let touch = PagingBubbleTouch(site: model.pagingSite(tab), tap: { tap(page) }, choose: choose, pan: { phase in pan(phase, size: size) })
        return PagingBubbleFace(page: page, dragging: dragging)
            .overlay { touch }
            .position(x: rest.x + drag.width, y: rest.y + drag.height)
            .transition(.scale(scale: 0.4).combined(with: .opacity))
            .modifier(PagingBubbleAccessibility(page: page, tap: { tap(page) }, choose: choose))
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
    let dragging: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if let page {
                Text(page, format: .number.grouping(.never))
                    .font(.system(size: page < 100 ? 18 : page < 1_000 ? 15 : 12, weight: .bold, design: .rounded)).monospacedDigit()
                    .minimumScaleFactor(0.6).lineLimit(1)
                    .contentTransition(.numericText(value: Double(page)))
            } else {
                Image(systemName: "arrow.down.to.line").font(.system(size: 17, weight: .semibold))
            }
        }
            .foregroundStyle(Design.accent)
            .padding(.horizontal, 6)
            .motion(Design.Motion.quick, value: page)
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
    enum Choice { case hide, always, never, report }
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
                case .report: ("Copy Paging Report", "stethoscope")
                }
                let action = UIAction(title: title, image: UIImage(systemName: symbol)) { _ in self?.surface.choose(choice) }
                switch choice {
                case .hide: action.subtitle = "Until this page is loaded again"
                case .always, .never: if let site { action.subtitle = "On \(site) · Site Controls can change it" }
                case .report: action.subtitle = "What the joined pages did, to paste and share"
                }
                return action
            }
            button.menu = UIMenu(title: site ?? "", children: [choose(.hide), UIMenu(options: .displayInline, children: [choose(.always), choose(.never)]),
                                                               UIMenu(options: .displayInline, children: [choose(.report)])])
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
    let tap: () -> Void
    let choose: (PagingBubbleTouch.Choice) -> Void

    func body(content: Content) -> some View {
        content
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(page.map { "Open page \($0)" } ?? "Load next pages")
            .accessibilityHint(page == nil ? "Joins the next pages of this list while you scroll" : "Opens the last page that joined, on its own")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { tap() }
            .accessibilityAction(named: "Hide") { choose(.hide) }
            .accessibilityAction(named: "Always load next pages on this website") { choose(.always) }
            .accessibilityAction(named: "Never load next pages on this website") { choose(.never) }
            .accessibilityIdentifier("browser.pagingBubble")
    }
}
