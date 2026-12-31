import SwiftUI
import WebKit
import FileManagerCore

/// What a pane shows: the page, or the start page, Reader, a blocked page or an error, with notices.
struct BrowserPaneContent: View {
    @ObservedObject var model: BrowserModel
    let tab: UUID
    var focusAddress: () -> Void
    var present: (BrowserPanel) -> Void
    var topInset: CGFloat = 0

    var body: some View {
        let start = model.showsStartPage(tab), page = model.page(tab)
        let showsWeb = !start && page.article == nil && page.error == nil && page.blocked == nil
        ZStack {
            if let web = model.displayedWebView(tab) {
                WebSurface(view: web, bars: model.bars, topInset: topInset, visible: showsWeb)
                    .opacity(showsWeb ? 1 : 0)
                    .accessibilityHidden(!showsWeb)
                    #if DEBUG && targetEnvironment(simulator)
                    .overlay(alignment: .leading) {
                        if PopupFixtureHitProbe.enabled { PopupFixtureHitProbe(web: web).frame(width: 1, height: 1) }
                    }
                    #endif
            }
            if start {
                BrowserStartPage(model: model, tab: tab, topInset: topInset, focusAddress: focusAddress, present: present)
                    .transition(.opacity)
                    .contentShape(Rectangle())
                    .simultaneousGesture(TapGesture().onEnded { model.focus(tab) })
                    .modifier(LeavesSelection())
            }
            if let article = page.article {
                ReaderView(model: model, tab: tab, article: article).id(article.id)
                    .padding(.top, topInset)
                    .simultaneousGesture(TapGesture().onEnded { model.focus(tab) })
                    .arrives(y: 18, scale: 0.98)
            }
            if let blocked = page.blocked {
                ShieldBlockedPage(model: model, tab: tab, url: blocked).padding(.top, topInset).arrives(scale: 0.98)
            } else if let failure = page.error {
                BrowserErrorPage(model: model, tab: tab, failure: failure).padding(.top, topInset).arrives(scale: 0.98)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            if model.landing == tab, let entry = model.tab(tab) {
                TabStill(model: model, snapshots: model.snapshots, tab: entry, inset: topInset)
                    .allowsHitTesting(false).accessibilityHidden(true)
                    .transition(.asymmetric(insertion: .identity, removal: .opacity))
            }
        }
        .clipped()
        .overlay(alignment: .top) { notices }
        .overlay {
            if !start, page.article == nil, page.error == nil, page.blocked == nil {
                PagingBubble(offers: model.pagingOffers, model: model, tab: tab, topInset: topInset)
            }
        }
        .overlay(alignment: .bottom) {
            if let zapper = model.zapper, zapper.tab == tab {
                ShieldZapperBar(model: model, state: zapper)
                    .padding(.horizontal, Design.Space.m).padding(.bottom, Design.Space.l)
                    .arrives(y: 40, scale: 0.94, anchor: .bottom)
            }
        }
        .motion(value: page.shieldNotice?.id)
        .motion(value: page.banner?.id)
        .motion(value: model.zapper?.tab)
        .motion(value: page.article?.id)
        .motion(Design.Motion.fade, value: start)
        .motion(Design.Motion.fade, value: page.blocked != nil || page.error != nil)
    }

    private var notices: some View {
        let page = model.page(tab)
        return VStack(spacing: Design.Space.s) {
            if let banner = page.banner {
                BrowserBannerView(model: model, tab: tab, banner: banner).id(banner.id).arrives(y: -28, scale: 0.94, anchor: .top)
            }
            if tab == model.selectedTab, let notice = page.shieldNotice, model.zapper == nil {
                ShieldBanner(model: model, notice: notice).id(notice.id).arrives(y: -28, scale: 0.94, anchor: .top)
            }
        }
        .padding(.horizontal, Design.Space.m).padding(.top, Design.Space.m)
        .modifier(BrowserBarRoom(bars: model.bars, height: topInset))
    }
}

struct WebSurface: UIViewRepresentable {
    let view: WKWebView
    let bars: BrowserBars
    /// All the room the bars take when they show.
    var topInset: CGFloat = 0
    var visible: Bool = true

    func makeUIView(context: Context) -> WebPageContainer { WebPageContainer() }

    func updateUIView(_ container: WebPageContainer, context: Context) {
        container.show(view, accessible: visible)
        container.follow(bars, inset: topInset)
    }
}

/// A tab's page as it was left, in the same place on screen.
struct TabStill: View {
    let model: BrowserModel
    @ObservedObject var snapshots: BrowserSnapshotCache
    let tab: BrowserTab
    let inset: CGFloat

    var body: some View {
        if let image = snapshots.sharp(tab.id) {
            GeometryReader { space in
                // The picture starts below the bars of its time, so the bottom edges line up.
                Image(uiImage: image).resizable()
                    .frame(width: space.size.width, height: space.size.width * image.size.height / max(1, image.size.width))
                    .frame(height: space.size.height, alignment: .bottom)
            }
            .background(Design.canvas)
            .clipped()
        } else { TabPicture(model: model, snapshots: snapshots, tab: tab).padding(.top, inset) }
    }
}
