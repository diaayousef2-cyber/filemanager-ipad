import SwiftUI
import WebKit
import FileManagerCore

/// Everything a pane's address bar needs from the browser view.
struct BrowserBarContext {
    var focusedAddress: Binding<UUID?>
    /// The panel that shows, and the tab whose button it comes from.
    var panel: BrowserPanelRequest?
    var present: (BrowserPanel) -> Void
    var dismissPanel: (UUID) -> Void
    var content: (BrowserPanelRequest) -> AnyView
    var showOverview: () -> Void
    var pullOverview: (OverviewPullPhase) -> Void
    var hold: (TabHold) -> Bool
    var swipeTabs: (UUID, TabSwipePhase) -> Void
}

/// A panel that opens out of its own button, like the site controls.
struct BrowserPanelPopover: ViewModifier {
    let context: BrowserBarContext
    let panel: BrowserPanel
    let tab: UUID

    func body(content: Content) -> some View {
        let request = context.panel.flatMap { $0.panel == panel && $0.tab == tab ? $0 : nil }
        content.popover(item: Binding(get: { request }, set: { value in
            if value == nil, let request { context.dismissPanel(request.id) }
        }), arrowEdge: .top) { presented in
            context.content(presented).frame(idealWidth: 440, idealHeight: 640)
                .presentationCompactAdaptation(.sheet)
        }
    }
}

/// One pane's bar: back, forward when there is something ahead, the address pill (site controls, host or
/// field, Reader, reload), downloads, detected media and the page menu. Beside another pane, and in a
/// narrow window, the strip above holds the sessions (and, beside another pane, the downloads).
struct BrowserPageBar: View {
    /// `narrow`: a slim window beside another app; the sessions wait in the page menu.
    enum Style { case wide, compact, narrow, split }
    @ObservedObject var model: BrowserModel
    let tab: UUID
    let style: Style
    let context: BrowserBarContext

    private var focused: Bool { context.focusedAddress.wrappedValue == tab }

    var body: some View {
        let slim = style == .compact || style == .narrow
        HStack(spacing: Design.Space.xxs) {
            BrowserHistoryButton(model: model, tab: tab, backward: true, present: context.present)
            ForwardSlot(shown: ahead) { BrowserHistoryButton(model: model, tab: tab, backward: false, present: context.present) }
            if style == .wide { BrowserSessionMenu(model: model, present: context.present) }
            BrowserAddressPill(model: model, tab: tab, style: style, context: context).layoutPriority(1)
            if style != .split, let center = model.downloads {
                DownloadsButton(center: center) { context.present(.downloads) }.modifier(BrowserPanelPopover(context: context, panel: .downloads, tab: tab))
            }
            BrowserMediaButton(model: model, tab: tab, context: context)
            BrowserPageMenu(model: model, tab: tab, compact: slim, sessions: style == .narrow, context: context)
        }
        .buttonStyle(.press)
        .padding(.horizontal, slim ? Design.Space.s : Design.Space.m).padding(.bottom, Design.Space.s).padding(.top, Design.Space.xxs)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .motion(value: ahead)
        .motion(Design.Motion.quick, value: focused)
        .zIndex(focused ? 2 : 0)
    }

    /// WebKit's own list says where Forward leads; what the page state tracks makes the bar ask again.
    private var ahead: Bool {
        let page = model.page(tab)
        _ = (page.canGoForward, page.generation)
        return model.canGoForward(tab)
    }
}

/// Back or Forward; held, the pages it leads to.
private struct BrowserHistoryButton: View {
    @ObservedObject var model: BrowserModel
    let tab: UUID
    let backward: Bool
    let present: (BrowserPanel) -> Void
    @State private var steps = 0

    var body: some View {
        let page = model.page(tab)
        let _ = (page.canGoBack, page.canGoForward, page.generation)
        Button {
            steps += 1
            if backward { model.goBack(tab) } else { model.goForward(tab) }
        } label: {
            IconLabel(symbol: backward ? "chevron.backward" : "chevron.forward").symbolEffect(backward ? .wiggle.backward : .wiggle.forward, value: steps)
        }
        .help(backward ? "Back" : "Forward")
        .accessibilityLabel(backward ? "Back" : "Forward")
        .accessibilityIdentifier(backward ? "browser.back" : "browser.forward")
        .accessibilityShowsLargeContentViewer { Label(backward ? "Back" : "Forward", systemImage: backward ? "chevron.backward" : "chevron.forward") }
        .disabled(backward ? !model.canGoBack(tab) : !model.canGoForward(tab))
        .contextMenu { places }
    }

    @ViewBuilder private var places: some View {
        if let list = model.views[tab]?.backForwardList {
            let items = backward ? Array(list.backList.suffix(18).reversed()) : Array(list.forwardList.prefix(18))
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                Button(item.title.flatMap { $0.isEmpty ? nil : $0 } ?? item.url.host ?? "Page") { model.go(to: item, in: tab) }
            }
        }
        if backward, tab == model.selectedTab {
            let origins = model.origins(of: tab)
            if !origins.isEmpty {
                Section("Previous Tabs") {
                    ForEach(origins) { origin in Button(origin.title, systemImage: "square.on.square") { model.goBack(toTab: origin.id) } }
                }
            }
        }
        if !model.incognito {
            Divider()
            Button("History", systemImage: "clock") { present(.history) }
        }
    }
}

/// Media found on the page: the count, and light in the button when the first one turns up.
private struct BrowserMediaButton: View {
    let model: BrowserModel
    let tab: UUID
    let context: BrowserBarContext
    var body: some View {
        let count = model.page(tab).media?.count ?? 0
        Button { model.focus(tab); context.present(.media) } label: {
            IconLabel(symbol: count > 0 ? "play.rectangle.fill" : "play.rectangle", badge: count)
                .symbolEffect(.bounce, value: count > 0)
        }
        .help("Detected Media")
        .accessibilityLabel("Detected Media").accessibilityValue("\(count) sources")
        .accessibilityShowsLargeContentViewer { Label("Detected Media", systemImage: "play.rectangle") }
        .accessibilityIdentifier("browser.detectedMedia")
        .modifier(BrowserPanelPopover(context: context, panel: .media, tab: tab))
    }
}

/// Room for a button that comes and goes: the address makes way first, then the button appears in it;
/// when it goes, the other way round.
private struct ForwardSlot<Content: View>: View {
    let shown: Bool
    @ViewBuilder var content: Content

    var body: some View {
        ZStack {
            if shown {
                content.transition(.asymmetric(insertion: .scale(scale: 0.4).combined(with: .opacity).animation(Design.Motion.quick.delay(Design.Motion.fadeDuration)),
                                               removal: .opacity.animation(Design.Motion.fade)))
            }
        }
        .frame(width: shown ? Design.Size.touch : 0)
    }
}
