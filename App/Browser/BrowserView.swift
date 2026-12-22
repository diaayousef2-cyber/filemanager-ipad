import SwiftUI
import WebKit
import FileManagerCore

enum BrowserPanel: String, Identifiable {
    case sessions, bookmarks, history, media, downloads, settings, addBookmark, clearData, images, site, popups
    var id: Self { self }
    /// Opens out of its button; the others are sheets.
    var floating: Bool { self == .media || self == .downloads || self == .site }
}

struct BrowserPanelRequest: Equatable, Identifiable {
    let id = UUID()
    let panel: BrowserPanel
    let owner: BrowserDocumentStamp
    var tab: UUID { owner.tab }

    @MainActor func available(in model: BrowserModel) -> Bool {
        guard model.browsingAvailable, owner.model == model.tabDragToken, owner.profile == model.selectedSession, tab == model.selectedTab else { return false }
        switch panel {
        case .site, .images, .addBookmark, .media, .popups: return model.holds(owner)
        default: return true // Browser-wide lists can stay open when their page reloads.
        }
    }
}

struct BrowserView: View {
    @ObservedObject var model: BrowserModel
    var showFiles: (() -> Void)?
    @Environment(\.vaultLock) private var lock
    @StateObject private var lift = TabLift()
    @State private var sheet: BrowserPanelRequest?
    @State private var panel: BrowserPanelRequest?
    /// What opens once the panel or sheet on screen is gone (one at a time can be presented).
    @State private var queued: BrowserPanelRequest?
    @State private var topBarHeight = 0.0
    @State private var paneBarHeight = 0.0
    @State private var size = CGSize.zero
    @State private var overview: OverviewRequest?
    @State private var dragShare: Double?
    @State private var tabSwipe: TabSwipe?
    @State private var groupDraft: TabGroupDraft?
    /// The pane whose address is being edited.
    @State private var focusedAddress: UUID?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        GeometryReader { geometry in browser(geometry) }
            .modifier(BrowserSurroundings(model: model, colorScheme: colorScheme, showFiles: showFiles))
            .coordinateSpace(name: "browserDrag")
            .background(Design.canvas)
            .toolbar(.hidden, for: .navigationBar)
            .sheet(item: presentationBinding(sheet, value: $sheet), onDismiss: showQueued) { request in
                if request.available(in: model) { panelView(request.panel, close: { closeSheet(request.id) }) }
            }
            .modifier(BrowserDownloadSheets(model: model, enabled: panel == nil, finished: { queued = makeRequest(.downloads) }, dismissed: showQueued))
            .sheet(item: $groupDraft) { draft in
                TabGroupEditor(model: model, draft: draft) { groupDraft = nil }
            }
            .alert("Browser", isPresented: Binding(get: { model.error != nil && !covered }, set: { if !$0 { model.error = nil } })) {
                Button("OK") { model.error = nil }
            } message: { Text(model.error ?? "") }
            .background { BrowserKeyCommands(model: model, focusAddress: { focusedAddress = model.selectedTab }, present: present, showOverview: showOverview) }
            .onChange(of: lock != nil || focusedAddress != nil || panel != nil || lift.held != nil, initial: true) { _, inUse in model.bars.pin(inUse) }
            .onChange(of: lift.held != nil) { _, held in if held { focusedAddress = nil } }
            .onChange(of: model.selectedTab) { _, _ in
                model.stopZapper()
                tabSwipe = nil
                purgeStaleRequests()
                if let focusedAddress, !model.visibleTabs.contains(focusedAddress) { self.focusedAddress = nil }
            }
            .onChange(of: activeDocument) { _, _ in purgeStaleRequests() }
            .onChange(of: model.shieldNotices[model.selectedTab]?.id) { _, id in
                guard id != nil, let notice = model.shieldNotices[model.selectedTab] else { return }
                if case .popups(let count, let site, _) = notice.kind {
                    UIAccessibility.post(notification: .announcement, argument: count == 1 ? "Blocked a pop-up from \(site)" : "Blocked \(count) pop-ups from \(site)")
                }
            }
            .onDisappear {
                queued = nil; panel = nil; sheet = nil; tabSwipe = nil
                lift.cancel(); model.bars.pin(false); model.stopZapper(); model.suspend()
            }
    }

    private func browser(_ geometry: GeometryProxy) -> some View {
        let width = geometry.size.width, bounds = geometry.frame(in: .global)
        let split = width >= 610 ? model.split : nil
        let style: BrowserPageBar.Style = split != nil ? .split : width < 570 ? .compact : .wide
        let inset = topBarHeight + (split == nil ? 0 : paneBarHeight)
        let dropArea = width >= 610 ? CGRect(x: bounds.minX, y: bounds.minY + inset, width: bounds.width, height: max(0, bounds.height - inset)) : CGRect.zero
        return ZStack(alignment: .top) {
            pageArea(split, width: width, inset: inset)
                .modifier(BrowserPromptAlert(model: model, enabled: !covered))
            topBar(split, style: style, inset: inset).zIndex(2)
        }
        .accessibilityHidden(overview != nil)
        .background { GeometryReader { BrowserTouchSpaceView(origin: $0.frame(in: .global).origin) }.accessibilityHidden(true) }
        .clipped()
        .background(model.privateLibrary ? Color.purple.opacity(0.10) : model.incognito ? Color.indigo.opacity(0.10) : Color.clear)
        .overlayPreferenceValue(AddressSuggestionsKey.self) { suggestionList($0) }
        .overlay(alignment: .bottom) { undoOffer.padding(.bottom, 18) }
        .overlay {
            TabLiftOverlay(model: model, lift: lift, bounds: bounds) { tab in groupDraft = TabGroupDraft(model, members: [tab]) }
        }
        .overlay {
            if let request = overview {
                TabOverview(model: model, request: request, page: { pageRect($0, share: split?.share ?? 0.5) }) { overview = nil }
                    .id(request.id)
                    .transition(.asymmetric(insertion: .identity, removal: .opacity))
                    .zIndex(5)
            }
        }
        .animation(Design.Motion.fade, value: overview?.id)
        .onChange(of: inset, initial: true) { _, now in model.bars.height = now }
        .onChange(of: geometry.size, initial: true) { _, now in size = now }
        .onChange(of: dropArea, initial: true) { _, now in lift.dropArea = now }
    }

    private func topBar(_ split: BrowserSplit?, style: BrowserPageBar.Style, inset: CGFloat) -> some View {
        BrowserBarReveal(bars: model.bars, distance: inset, measured: { topBarHeight = $0 }) {
            VStack(spacing: 0) {
                BrowserTabStrip(model: model, lift: lift, style: style, context: context, showFiles: showFiles)
                if split == nil { paneBar(model.selectedTab, style: style) }
            }
            .background(.bar)
        }
    }

    private func suggestionList(_ suggestions: AddressSuggestions?) -> some View {
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                if let suggestions {
                    let place = proxy[suggestions.bounds]
                    Color.clear.contentShape(Rectangle())
                        .padding(.top, place.maxY)
                        .onTapGesture { focusedAddress = nil }
                        .accessibilityHidden(true)
                    suggestions.content.frame(width: place.width)
                        .grows(at: CGPoint(x: place.minX, y: place.maxY + 5), from: CGPoint(x: place.midX, y: place.maxY), in: proxy.size, scale: 0.96)
                }
            }
            .motion(Design.Motion.quick, value: suggestions != nil)
        }
    }

    /// Something is presented over the browser: questions and errors wait.
    private var covered: Bool {
        sheet != nil || panel != nil || overview != nil || groupDraft != nil || lift.held != nil || model.streamRequest != nil || model.detection != nil
    }

    private var context: BrowserBarContext {
        BrowserBarContext(focusedAddress: $focusedAddress, panel: panel, present: present, dismissPanel: { id in if panel?.id == id { panel = nil } }, content: popover,
                          showOverview: showOverview, hold: { lift.handle($0, model: model) }, swipeTabs: swipeTabs)
    }

    private func paneBar(_ tab: UUID, style: BrowserPageBar.Style) -> some View {
        BrowserPaneBar(model: model, tab: tab, style: style, context: context).id(tab)
    }

    private var undoOffer: some View {
        ZStack {
            if let batch = model.closedBatch, batch.session == model.selectedSession, overview == nil {
                HStack(spacing: 14) {
                    Text("Closed \(batch.tabs.count) Tabs").font(.subheadline.weight(.medium))
                    Button { Design.Motion.run { model.undoClose() } } label: {
                        Text("Undo").font(.subheadline.weight(.semibold)).foregroundStyle(Design.accent)
                            .frame(minWidth: 54, minHeight: 44).contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("browser.undoClose")
                }
                .buttonStyle(.press)
                .padding(.leading, 20).padding(.trailing, 10)
                .background(.regularMaterial, in: Capsule())
                .overlay { Capsule().strokeBorder(.quaternary).allowsHitTesting(false) }
                .shadow(color: .black.opacity(0.18), radius: 12, y: 5)
                .id(batch.id)
                .arrives(y: 40, scale: 0.94, anchor: .bottom)
            }
        }
        .motion(value: model.closedBatch?.id)
    }

    // MARK: Panes

    private func pageArea(_ split: BrowserSplit?, width: CGFloat, inset: CGFloat) -> some View {
        let share = dragShare ?? split?.share ?? 0.5
        let leadingWidth = width * share
        let ids = split.map { [$0.leading, $0.trailing] } ?? [model.selectedTab]
        let preview = lift.leading
        return HStack(spacing: 0) {
            ForEach(ids, id: \.self) { tab in
                BrowserPaneContent(model: model, tab: tab, focusAddress: { focusedAddress = tab }, present: present, topInset: inset)
                    .overlay(alignment: .top) {
                        if split != nil {
                            BrowserBarReveal(bars: model.bars, distance: inset, measured: { paneBarHeight = $0 }) {
                                paneBar(tab, style: .split).background(.bar)
                            }
                            .padding(.top, topBarHeight)
                        }
                    }
                    .frame(width: split == nil ? width : tab == split?.leading ? leadingWidth : width - leadingWidth)
                    // A pane joins and leaves from its own side; a page that takes another's place is simply there.
                    .transition(split == nil ? AnyTransition.identity : AnyTransition(PageJoin(leading: tab == split?.leading)))
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(split == nil ? "Web page" : tab == model.selectedTab ? "Focused pane" : "Other pane")
            }
        }
        .frame(maxHeight: .infinity)
        .offset(x: tabSwipe?.x ?? 0)
        .overlay(alignment: .topLeading) { swipedPage(width: width, inset: inset) }
        .contentShape(Rectangle())
        .motion(value: split != nil)
        .overlay(alignment: .leading) {
            if split != nil {
                splitHandle(width: width, share: share)
                    .modifier(BrowserBarRoom(bars: model.bars, height: topBarHeight))
                    .offset(x: leadingWidth - 11)
                    .transition(.opacity)
            }
        }
        .scaleEffect(split == nil && preview != nil && !reduceMotion ? 0.93 : 1, anchor: preview == true ? .trailing : .leading)
        .offset(x: split == nil && !reduceMotion ? (preview.map { $0 ? width * 0.11 : -width * 0.11 } ?? 0) : 0)
        .overlay {
            if let preview, let held = lift.held, let tab = model.tab(held.item.tab) {
                HStack(spacing: 6) {
                    if !preview { Spacer(minLength: 0) }
                    splitTarget(tab, leading: preview)
                        .frame(width: width * 0.46)
                    if preview { Spacer(minLength: 0) }
                }
                .padding(.horizontal, 10)
                .padding(.top, inset + 10)
                .padding(.bottom, 10)
                .id(preview)
                .arrives(x: preview ? -30 : 30, scale: 0.96, anchor: preview ? .leading : .trailing)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
    }

    /// Where a tab's page shows, below the bars, in the browser's space.
    private func pageRect(_ tab: UUID, share: Double) -> CGRect {
        let visible = model.bars.visibility, top = topBarHeight * visible
        guard let split = model.split, size.width >= 610 else { return CGRect(x: 0, y: top, width: size.width, height: max(1, size.height - top)) }
        let inset = top + paneBarHeight * visible, leading = size.width * share, height = max(1, size.height - inset)
        return split.leading == tab ? CGRect(x: 0, y: inset, width: leading, height: height) : CGRect(x: leading, y: inset, width: size.width - leading, height: height)
    }

    // MARK: Swiping between tabs

    private static let pageGap: CGFloat = 14

    /// A sideways swipe on the address pulls the neighbouring tab in, following the finger.
    private func swipeTabs(_ tab: UUID, _ phase: TabSwipePhase) {
        let width = max(1, size.width)
        guard model.browsingAvailable, model.selectedTab == tab, tabSwipe?.settling != true else { return }
        switch phase {
        case .moved(let x):
            guard model.split == nil, !reduceMotion else { return }
            let neighbour = model.adjacentTab(tab, forward: x < 0)
            // The outgoing pane is still live throughout the gesture. selectTab captures it once
            // on commit; a cancelled swipe should never render an extra full-screen snapshot.
            var swipe = tabSwipe ?? TabSwipe(profile: model.selectedSession, tab: tab)
            swipe.x = neighbour == nil ? x / 5 : x; swipe.neighbour = neighbour
            tabSwipe = swipe
        case .ended(let x, let velocity):
            let forward = x < 0, neighbour = model.adjacentTab(tab, forward: forward)
            guard let swipe = tabSwipe else {
                if model.split == nil, let neighbour, abs(x) > 50 { model.selectTab(neighbour) }
                return
            }
            tabSwipe?.settling = true
            let far = abs(x + velocity * 0.2) > width * 0.35, flick = abs(x) > 50 && abs(velocity) > 260
            guard let neighbour, far || flick, x * velocity >= -1 else {
                Design.Motion.run { tabSwipe?.x = 0 } then: { if tabSwipe?.id == swipe.id { tabSwipe = nil } }
                return
            }
            Design.Motion.run { tabSwipe?.x = forward ? -width - Self.pageGap : width + Self.pageGap } then: {
                guard tabSwipe?.id == swipe.id else { return }
                var quiet = Transaction(); quiet.disablesAnimations = true
                withTransaction(quiet) {
                    tabSwipe = nil
                    if swipe.canCommit(in: model, neighbour: neighbour, forward: forward) { model.selectTab(neighbour) }
                }
            }
        }
    }

    @ViewBuilder private func swipedPage(width: CGFloat, inset: CGFloat) -> some View {
        if let swipe = tabSwipe, let id = swipe.neighbour, let tab = model.tab(id) {
            Group {
                if model.showsStartPage(id) {
                    BrowserStartPage(model: model, tab: id, focusAddress: {}, present: { _ in }).padding(.top, inset).background(Design.canvas)
                } else { TabStill(model: model, snapshots: model.snapshots, tab: tab, inset: inset) }
            }
            .frame(width: width)
            .offset(x: swipe.x + (swipe.x < 0 ? width + Self.pageGap : -width - Self.pageGap))
            .allowsHitTesting(false).accessibilityHidden(true)
            .transition(.identity)
        }
    }

    private func splitTarget(_ tab: BrowserTab, leading: Bool) -> some View {
        ZStack {
            if let image = model.snapshots.images[tab.id] {
                GeometryReader { geometry in
                    Image(uiImage: image).resizable().scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .clipped()
                }
                .opacity(0.66)
            }
            Label(leading ? "Open on Left" : "Open on Right", systemImage: leading ? "rectangle.leadinghalf.inset.filled" : "rectangle.trailinghalf.inset.filled")
                .font(.headline)
                .padding(.horizontal, 18).padding(.vertical, 12)
                .background(.regularMaterial, in: Capsule())
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(Design.accent.opacity(0.73), lineWidth: 2) }
        .shadow(color: .black.opacity(0.20), radius: 14, y: 5)
    }

    private func splitHandle(width: CGFloat, share: Double) -> some View {
        Rectangle().fill(Color(uiColor: .separator)).frame(width: 1)
            .frame(width: 22)
            .overlay { Capsule().fill(Color.secondary.opacity(0.75)).frame(width: 5, height: 44) }
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { Design.Motion.run { model.setSplitShare(0.5, final: true) } }
            .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global).onChanged { value in
                let start = model.split?.share ?? 0.5
                let wanted = min(1, max(0, start + value.translation.width / max(1, width)))
                // The middle holds on a little, with a tick when the panes become equal.
                let next = abs(wanted - 0.5) < 0.012 ? 0.5 : wanted
                if next == 0.5, let dragShare, dragShare != 0.5 { UISelectionFeedbackGenerator().selectionChanged() }
                dragShare = next
            }.onEnded { _ in
                Design.Motion.run(Design.Motion.lift) {
                    if let share = dragShare, let split = model.split {
                        if share <= 0.1 { model.closeSplit(keeping: split.trailing) }
                        else if share >= 0.9 { model.closeSplit(keeping: split.leading) }
                        else { model.setSplitShare(share, final: true) }
                    }
                    dragShare = nil
                }
            })
            .hoverEffect(.highlight)
            .accessibilityElement()
            .accessibilityLabel("Pane divider")
            .accessibilityValue("\(Int(share * 100)) percent")
            .accessibilityAdjustableAction { direction in
                model.setSplitShare(share + (direction == .increment ? 0.05 : -0.05), final: true)
            }
            .accessibilityIdentifier("browser.splitHandle")
    }

    // MARK: Panels

    private var activeDocument: BrowserDocumentStamp? {
        guard panel != nil || queued != nil || sheet != nil else { return nil }
        return model.documentStamp(for: model.selectedTab)
    }

    /// Ignore late dismissals of an earlier instance (including reopening the very same panel).
    private func presentationBinding<T: Identifiable>(_ current: T?, value: Binding<T?>) -> Binding<T?> {
        Binding(get: { value.wrappedValue }, set: { requested in
            if requested == nil, let id = current?.id, value.wrappedValue?.id == id { value.wrappedValue = nil }
        })
    }

    private func makeRequest(_ destination: BrowserPanel) -> BrowserPanelRequest? {
        model.documentStamp(for: model.selectedTab).map { BrowserPanelRequest(panel: destination, owner: $0) }
    }

    private func purgeStaleRequests() {
        if let queued, !queued.available(in: model) { self.queued = nil }
        if let sheet, !sheet.available(in: model) { self.sheet = nil }
        if let panel, !panel.available(in: model) { self.panel = nil }
    }

    private func present(_ destination: BrowserPanel) {
        guard let request = makeRequest(destination) else { return }
        focusedAddress = nil; model.error = nil
        if let opened = panel ?? sheet {
            guard opened.panel != destination || !opened.available(in: model) else { return }
            queued = request; panel = nil; sheet = nil
        } else if queued != nil || model.streamRequest != nil || model.detection != nil { queued = request }
        else { show(request) }
    }

    private func show(_ request: BrowserPanelRequest) {
        guard request.available(in: model) else { return }
        if request.panel == .media { model.scanMedia() }
        if request.panel.floating { panel = request } else { sheet = request }
    }

    private func showQueued() {
        guard let next = queued, panel == nil, sheet == nil, model.streamRequest == nil, model.detection == nil else { return }
        queued = nil; show(next)
    }

    /// A floating panel's content, with the sheets that can open over it.
    private func popover(_ request: BrowserPanelRequest) -> AnyView {
        guard request.available(in: model) else { return AnyView(EmptyView()) }
        return AnyView(panelView(request.panel, close: { if panel?.id == request.id { panel = nil } })
            .modifier(BrowserDownloadSheets(model: model, enabled: panel?.id == request.id, finished: {
                if request.available(in: model) { queued = makeRequest(.downloads) }
            }, dismissed: {
                guard panel?.id == request.id, let next = queued else { return }
                if next.panel == request.panel { queued = nil } else { panel = nil }
            }))
            .onDisappear(perform: showQueued))
    }

    private func showOverview() {
        guard overview == nil else { return }
        focusedAddress = nil
        queued = nil; panel = nil; tabSwipe = nil; lift.cancel()
        let picture = model.captureNow(model.selectedTab)
        for id in model.visibleTabs where id != model.selectedTab { model.captureNow(id) }
        overview = OverviewRequest(tab: model.selectedTab, picture: picture)
    }

    @ViewBuilder private func panelView(_ panel: BrowserPanel, close: @escaping () -> Void) -> some View {
        switch panel {
        case .sessions: BrowserSessionsPanel(model: model, close: close)
        case .bookmarks: BrowserBookmarksPanel(model: model, close: close)
        case .history: BrowserHistoryPanel(model: model, close: close)
        case .settings: BrowserSettingsPanel(model: model, close: close)
        case .addBookmark: BookmarkEditor(model: model, existing: model.bookmark(for: model.selectedTab), close: close)
        case .clearData: BrowsingDataView(model: model, close: close)
        case .images: PageImagesPanel(model: model, close: close) { present(.downloads) }
        case .media: BrowserMediaPanel(model: model, showDownloads: { present(.downloads) })
        case .downloads:
            if let center = model.downloads { DownloadsView(center: center, browser: model) }
        case .site: BrowserSitePanel(model: model, close: close)
        case .popups:
            NavigationStack {
                PopupManager(model: model)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done", action: close) } }
            }
        }
    }

    private func closeSheet(_ id: UUID) {
        guard sheet?.id == id else { return }
        model.error = nil; sheet = nil
    }
}

/// The quality picker and Advanced Detection. They open over a panel that is showing, or over the browser.
private struct BrowserDownloadSheets: ViewModifier {
    @ObservedObject var model: BrowserModel
    let enabled: Bool
    /// A download was started: the list of downloads is next.
    var finished: () -> Void
    var dismissed: () -> Void

    func body(content: Content) -> some View {
        let profile = model.selectedSession
        let stream = enabled ? model.streamRequest : nil, detection = enabled ? model.detection : nil
        return content
            .sheet(item: Binding(get: { stream }, set: { value in
                if value == nil, let id = stream?.id, model.streamRequest?.id == id { model.streamRequest = nil }
            }), onDismiss: dismissed) { request in
                if let center = model.downloads {
                    StreamOptionsSheet(request: request, browser: model, center: center) {
                        if model.browsingAvailable && model.selectedSession == (request.session ?? profile) { finished() }
                    }
                }
            }
            .sheet(item: Binding(get: { detection }, set: { value in
                if value == nil, let id = detection?.id, model.detection?.id == id { model.detection = nil }
            }), onDismiss: dismissed) { request in
                if let center = model.downloads {
                    AdvancedDetectionView(request: request, model: model, center: center) {
                        if model.browsingAvailable && model.selectedSession == request.session { finished() }
                    }
                }
            }
    }
}

/// The tab overview as it was asked for, with the page it grows out of.
struct OverviewRequest: Identifiable {
    let id = UUID()
    let tab: UUID
    let picture: UIImage?
}

/// A swipe on the address bar between tabs.
enum TabSwipePhase { case moved(CGFloat), ended(CGFloat, velocity: CGFloat) }

struct TabSwipe {
    let id = UUID()
    let profile: UUID
    let tab: UUID
    var x: CGFloat = 0
    var neighbour: UUID?
    var settling = false

    @MainActor func canCommit(in model: BrowserModel, neighbour: UUID, forward: Bool) -> Bool {
        model.browsingAvailable && model.selectedSession == profile && model.selectedTab == tab && model.split == nil &&
            model.adjacentTab(tab, forward: forward) == neighbour
    }
}

/// A pane that joins or leaves a split from its own side.
private struct PageJoin: Transition {
    let leading: Bool
    func body(content: Content, phase: TransitionPhase) -> some View {
        content
            .scaleEffect(phase.isIdentity ? 1 : 0.91, anchor: leading ? .leading : .trailing)
            .offset(x: phase.isIdentity ? 0 : leading ? -34 : 34)
            .opacity(phase.isIdentity ? 1 : 0)
    }
}

/// A pane's bar with its own observation of the page (loading, back and forward).
private struct BrowserPaneBar: View {
    @ObservedObject var model: BrowserModel
    let tab: UUID
    let style: BrowserPageBar.Style
    let context: BrowserBarContext
    @StateObject private var page = WebPageState()

    var body: some View {
        if let web = model.liveWebView(tab) {
            BrowserPageBar(model: model, tab: tab, view: page, style: style, context: context)
                .task(id: ObjectIdentifier(web)) { page.observe(web) }
        }
    }
}

/// What a pane shows: the page, or the start page, Reader, a blocked page or an error, with notices.
struct BrowserPaneContent: View {
    @ObservedObject var model: BrowserModel
    let tab: UUID
    var focusAddress: () -> Void
    var present: (BrowserPanel) -> Void
    var topInset: CGFloat = 0

    var body: some View {
        let start = model.showsStartPage(tab)
        let focused = tab == model.selectedTab
        ZStack {
            if let web = model.liveWebView(tab) {
                WebSurface(view: web, bars: model.bars, topInset: topInset)
                    .opacity(start || model.readerArticles[tab] != nil ? 0 : 1)
                    .accessibilityHidden(start || model.readerArticles[tab] != nil)
            }
            if start {
                BrowserStartPage(model: model, tab: tab, focusAddress: focusAddress, present: present)
                    .padding(.top, topInset)
                    .transition(.opacity)
                    .contentShape(Rectangle())
                    .simultaneousGesture(TapGesture().onEnded { model.focus(tab) })
            }
            if let article = model.readerArticles[tab] {
                ReaderView(model: model, tab: tab, article: article).id(article.id)
                    .padding(.top, topInset)
                    .simultaneousGesture(TapGesture().onEnded { model.focus(tab) })
                    .arrives(y: 18)
            }
            if let blocked = model.blockedPages[tab] {
                ShieldBlockedPage(model: model, url: blocked).padding(.top, topInset).arrives(scale: 0.98)
            } else if let failure = model.pageErrors[tab] {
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
        .overlay(alignment: .top) {
            VStack(spacing: 8) {
                if let banner = model.banners[tab] {
                    BrowserBannerView(model: model, tab: tab, banner: banner).id(banner.id)
                        .arrives(y: -24, scale: 0.96, anchor: .top)
                }
                if focused, let notice = model.shieldNotices[tab], model.zapper == nil {
                    ShieldBanner(model: model, notice: notice).id(notice.id)
                        .arrives(y: -24, scale: 0.96, anchor: .top)
                }
            }
            .padding(.horizontal, 12).padding(.top, 10)
            .modifier(BrowserBarRoom(bars: model.bars, height: topInset))
        }
        .overlay {
            if !start, model.readerArticles[tab] == nil, model.pageErrors[tab] == nil, model.blockedPages[tab] == nil {
                PagingBubble(offers: model.pagingOffers, model: model, tab: tab, topInset: topInset)
            }
        }
        .overlay(alignment: .bottom) {
            if let zapper = model.zapper, zapper.tab == tab {
                ShieldZapperBar(model: model, state: zapper)
                    .padding(.horizontal, 12).padding(.bottom, 14)
                    .arrives(y: 30, scale: 0.96, anchor: .bottom)
            }
        }
        .motion(value: model.shieldNotices[tab]?.id)
        .motion(value: model.banners[tab]?.id)
        .motion(value: model.zapper?.tab)
        .motion(value: model.readerArticles[tab]?.id)
        .motion(Design.Motion.fade, value: start)
        .motion(Design.Motion.fade, value: model.blockedPages[tab] != nil || model.pageErrors[tab] != nil)
    }
}

struct WebSurface: UIViewRepresentable {
    let view: WKWebView
    let bars: BrowserBars
    /// All the room the bars take when they show.
    var topInset: CGFloat = 0

    func makeUIView(context: Context) -> WebPageContainer { WebPageContainer() }

    func updateUIView(_ container: WebPageContainer, context: Context) {
        container.show(view)
        container.follow(bars, inset: topInset)
    }
}

/// A tab's page as it was left, in the same place on screen.
struct TabStill: View {
    @ObservedObject var model: BrowserModel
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
            .background(Color(uiColor: .systemBackground))
            .clipped()
        } else { TabPicture(model: model, snapshots: snapshots, tab: tab).padding(.top, inset) }
    }
}

/// Keyboard shortcuts for the browser (hidden buttons; each also has a visible control).
private struct BrowserKeyCommands: View {
    @ObservedObject var model: BrowserModel
    var focusAddress: () -> Void
    var present: (BrowserPanel) -> Void
    var showOverview: () -> Void

    var body: some View {
        Group {
            Button("Open Location", action: focusAddress).keyboardShortcut("l", modifiers: .command)
            Button("New Tab") { model.newTab() }.keyboardShortcut("t", modifiers: .command)
            Button("Close Tab") { model.closeTab(model.selectedTab) }.keyboardShortcut("w", modifiers: .command)
            Button("Reopen Closed Tab", action: model.reopenTab).keyboardShortcut("t", modifiers: [.command, .shift])
            Button("Reload") { model.reload() }.keyboardShortcut("r", modifiers: .command)
            Button("Back") { model.goBack() }.keyboardShortcut("[", modifiers: .command)
            Button("Forward") { model.goForward() }.keyboardShortcut("]", modifiers: .command)
            Button("Find") { model.currentView.findInteraction?.presentFindNavigator(showingReplace: false) }.keyboardShortcut("f", modifiers: .command)
            Button("Add or Edit Bookmark") { if model.currentPageURL != nil, !model.incognito { present(.addBookmark) } }.keyboardShortcut("d", modifiers: .command)
            Group {
                Button("Show Downloads") { present(.downloads) }.keyboardShortcut("l", modifiers: [.command, .option])
                Button("Print") { model.printPage(model.selectedTab) }.keyboardShortcut("p", modifiers: .command)
                Button("Duplicate Tab") { model.duplicateTab(model.selectedTab) }.keyboardShortcut("k", modifiers: [.command, .shift])
                Button("New Incognito Tab") { if model.incognito { model.newTab() } else { model.enterIncognito() } }.keyboardShortcut("n", modifiers: [.command, .shift])
                Button("Reload from the Website") { model.reloadFromOrigin(model.selectedTab) }.keyboardShortcut("r", modifiers: [.command, .option])
            }
            Button("Bookmarks") { present(.bookmarks) }.keyboardShortcut("b", modifiers: [.command, .option])
            Button("History") { present(.history) }.keyboardShortcut("y", modifiers: .command)
            Button("Tab Overview", action: showOverview).keyboardShortcut("\\", modifiers: [.command, .shift])
            Button("Reader") { model.toggleReader() }.keyboardShortcut("r", modifiers: [.command, .shift])
            Button("Site Controls") { present(.site) }.keyboardShortcut(",", modifiers: [.command, .shift])
            Button("Zoom In") { model.zoom(larger: true) }.keyboardShortcut("+", modifiers: .command)
            Button("Zoom Out") { model.zoom(larger: false) }.keyboardShortcut("-", modifiers: .command)
            Button("Actual Size") { model.zoom(reset: true) }.keyboardShortcut("0", modifiers: .command)
            Button("Next Tab") { if let next = model.adjacentTab(model.selectedTab, forward: true, wrapping: true) { model.selectTab(next) } }.keyboardShortcut(.tab, modifiers: .control)
            Button("Previous Tab") { if let next = model.adjacentTab(model.selectedTab, forward: false, wrapping: true) { model.selectTab(next) } }.keyboardShortcut(.tab, modifiers: [.control, .shift])
            ForEach(1..<10) { number in
                Button("Tab \(number)") {
                    let list = model.tabs
                    guard !list.isEmpty else { return }
                    model.selectTab(number == 9 ? list[list.count - 1].id : list[min(number - 1, list.count - 1)].id)
                }.keyboardShortcut(KeyEquivalent(Character(String(number))), modifiers: .command)
            }
        }
        .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true).allowsHitTesting(false)
    }
}

/// What the browser keeps in step with outside its own layout: the iPad's dark mode, the translation
/// sessions, and leaving for the files once the last tab is closed.
private struct BrowserSurroundings: ViewModifier {
    @ObservedObject var model: BrowserModel
    let colorScheme: ColorScheme
    let showFiles: (() -> Void)?

    func body(content: Content) -> some View {
        content
            .onChange(of: colorScheme, initial: true) { _, scheme in model.setSystemDark(scheme == .dark) }
            .background { PageTranslationHost(translator: model.translator) }
            .onChange(of: model.lastTabClosed) { _, _ in showFiles?() }
    }
}
