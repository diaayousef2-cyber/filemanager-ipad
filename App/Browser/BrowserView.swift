import SwiftUI
import WebKit
import FileManagerCore

enum BrowserPanel: String, Identifiable {
    case sessions, bookmarks, history, media, downloads, settings, addBookmark, clearData, images
    var id: Self { self }
    var floating: Bool { self == .media || self == .downloads }
}

struct BrowserPanelAnchor: Hashable {
    let panel: BrowserPanel
    let tab: UUID
}

struct BrowserPanelAnchors: PreferenceKey {
    static let defaultValue: [BrowserPanelAnchor: Anchor<CGRect>] = [:]

    static func reduce(value: inout [BrowserPanelAnchor: Anchor<CGRect>], nextValue: () -> [BrowserPanelAnchor: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

struct BrowserView: View {
    @ObservedObject var model: BrowserModel
    var embedded = false
    var showFiles: (() -> Void)?
    var lock: (() -> Void)?
    @State private var sheet: BrowserPanel?
    @State private var bubble: BrowserPanel?
    @State private var tabDrag: (item: BrowserTabDrag, point: CGPoint)?
    @State private var tabFrames: [UUID: CGRect] = [:]
    @State private var frozenTabFrames: [UUID: CGRect] = [:]
    @State private var insertion: Int?
    @State private var splitPreview: Bool?
    @State private var topBarHeight = 0.0
    @State private var paneBarHeight = 0.0
    @State private var stripFrame = CGRect.zero
    @State private var pageFrame = CGRect.zero
    @State private var sitePopover: UUID?
    @State private var overview: OverviewRequest?
    @State private var dragShare: Double?
    @State private var tabSwipe: TabSwipe?
    @State private var groupDraft: TabGroupDraft?
    @FocusState private var focusedAddress: UUID?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let compact = width < 570
            let split = width >= 610 ? model.split : nil
            let visibility = focusedAddress == nil && tabDrag == nil && bubble == nil ? model.barVisibility : 1
            ZStack(alignment: .top) {
                pageArea(split, width: width, visibility: visibility)
                    .modifier(BrowserPromptAlert(model: model, enabled: sheet == nil && bubble == nil && overview == nil && sitePopover == nil && groupDraft == nil))
                BrowserChromeReveal(visibility: visibility, measured: { topBarHeight = $0 }) {
                    VStack(spacing: 0) {
                        BrowserTabStrip(model: model, showOverview: { showOverview() }, showGroup: { showOverview(group: $0) },
                                        newGroup: { groupDraft = TabGroupDraft(model) },
                                        showFiles: showFiles, lock: lock,
                                        drag: dragActions, dragTab: tabDrag?.item.tab,
                                        displacement: tabDisplacements)
                            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("browserDrag")) } action: { stripFrame = $0 }
                        if split == nil { paneBar(model.selectedTab, style: compact ? .compact : .wide) }
                        if !compact, model.preferences.favoritesBar, !model.incognito, !model.bookmarks.favorites.isEmpty {
                            BrowserFavoritesBar(model: model).arrives(y: -12)
                        }
                    }
                    .motion(value: model.preferences.favoritesBar && !model.incognito && !model.bookmarks.favorites.isEmpty)
                    .background(.bar)
                }
                .zIndex(2)
            }
            .accessibilityHidden(overview != nil)
            .clipped()
            .background(model.privateLibrary ? Color.purple.opacity(0.10) : model.incognito ? Color.indigo.opacity(0.10) : Color.clear)
            .overlayPreferenceValue(AddressSuggestionsKey.self) { suggestions in
                GeometryReader { proxy in
                    ZStack(alignment: .topLeading) {
                        if let suggestions {
                            let bounds = proxy[suggestions.bounds]
                            Color.clear.contentShape(Rectangle())
                                .padding(.top, bounds.maxY)
                                .onTapGesture { focusedAddress = nil }
                                .accessibilityHidden(true)
                            suggestions.content
                                .frame(width: bounds.width)
                                .arrives(y: -10, scale: 0.97, anchor: .top)
                                .offset(x: bounds.minX, y: bounds.maxY + 5)
                        }
                    }
                    .motion(Design.Motion.quick, value: suggestions != nil)
                }
            }
            .overlayPreferenceValue(BrowserPanelAnchors.self) { anchors in
                GeometryReader { proxy in
                    ZStack(alignment: .topLeading) {
                        if let bubble {
                            let bounds = anchors[BrowserPanelAnchor(panel: bubble, tab: model.selectedTab)].map { proxy[$0] }
                            let panelWidth = min(470, max(0, proxy.size.width - 24))
                            let x = max(12, min(proxy.size.width - panelWidth - 12, (bounds?.maxX ?? proxy.size.width) - panelWidth))
                            let y = (bounds?.maxY ?? (topBarHeight + (split == nil ? 0 : paneBarHeight))) + 6
                            // Grows out of the button that opened it.
                            let source = UnitPoint(x: panelWidth > 0 ? min(1, max(0, ((bounds?.midX ?? proxy.size.width) - x) / panelWidth)) : 1, y: 0)
                            Color.clear.contentShape(Rectangle())
                                .onTapGesture { self.bubble = nil }
                                .accessibilityHidden(true)
                            panelView(bubble, close: { self.bubble = nil })
                                .frame(width: panelWidth, height: min(620, max(96, proxy.size.height - y - 12)))
                                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Design.Radius.panel))
                                .clipShape(RoundedRectangle(cornerRadius: Design.Radius.panel))
                                .overlay { RoundedRectangle(cornerRadius: Design.Radius.panel).strokeBorder(.quaternary).allowsHitTesting(false) }
                                .shadow(color: .black.opacity(0.23), radius: 22, y: 8)
                                .accessibilityAction(.escape) { self.bubble = nil }
                                .accessibilityAddTraits(.isModal)
                                .id(bubble)
                                .arrives(scale: 0.86, anchor: source)
                                .offset(x: x, y: y)
                        }
                    }
                    .motion(value: bubble)
                }
                .allowsHitTesting(bubble != nil)
            }
            .overlay(alignment: .topLeading) {
                if let tabDrag, let tab = model.tab(tabDrag.item.tab) {
                    HStack(spacing: 8) {
                        SiteIcon(icons: model.icons, address: tab.address, title: tab.title, size: 18)
                        Text(tab.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    }
                    .padding(.horizontal, 16).frame(height: 43)
                    .frame(maxWidth: 248)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 13))
                    .overlay { RoundedRectangle(cornerRadius: 13).strokeBorder(Design.accent.opacity(0.35)) }
                    .shadow(color: .black.opacity(0.27), radius: 15, y: 7)
                    .scaleEffect(splitPreview == nil ? 1.05 : 0.96)
                    .rotationEffect(.degrees(reduceMotion ? 0 : splitPreview.map { $0 ? -4 : 4 } ?? 0))
                    .position(x: tabDrag.point.x, y: max(23, tabDrag.point.y - 29))
                    .arrives(scale: 0.8)
                    .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .overlay {
                if let request = overview {
                    TabOverview(model: model, request: request, page: { pageRect($0, width: width, share: split?.share ?? 0.5) }) { overview = nil }
                        .id(request.id)
                        .transition(.asymmetric(insertion: .identity, removal: .opacity))
                        .zIndex(5)
                }
            }
            .animation(Design.Motion.fade, value: overview?.id)
        }
        .coordinateSpace(name: "browserDrag")
        .onPreferenceChange(BrowserTabFramesKey.self) { tabFrames = $0 }
        .background(Design.canvas)
        .toolbar(embedded ? .automatic : .hidden, for: .navigationBar)
        .sheet(item: $sheet) { panel in panelView(panel, close: dismiss) }
        .sheet(item: $model.streamRequest) { request in
            if let center = model.downloads {
                StreamOptionsSheet(request: request, browser: model, center: center) { present(.downloads) }
            }
        }
        .sheet(item: $model.detection) { request in
            if let center = model.downloads {
                AdvancedDetectionView(request: request, model: model, center: center) { if bubble != .downloads { present(.downloads) } }
            }
        }
        .sheet(item: $groupDraft) { draft in
            TabGroupEditor(model: model, draft: draft) { groupDraft = nil }
        }
        .alert("Browser", isPresented: Binding(get: { model.error != nil && sheet == nil && bubble == nil && sitePopover == nil && model.streamRequest == nil && model.detection == nil },
                                               set: { if !$0 { model.error = nil } })) {
            Button("OK") { model.error = nil }
        } message: { Text(model.error ?? "") }
        .background {
            BrowserKeyCommands(model: model, focusAddress: { focusedAddress = model.selectedTab }, present: present, showOverview: { showOverview() },
                               siteControls: { sitePopover = model.selectedTab })
        }
        .onChange(of: model.selectedTab) { _, _ in
            model.stopZapper()
            bubble = nil
            if let focusedAddress, !model.visibleTabs.contains(focusedAddress) { self.focusedAddress = nil }
        }
        .onChange(of: model.shieldNotices[model.selectedTab]?.id) { _, id in
            guard id != nil, let notice = model.shieldNotices[model.selectedTab] else { return }
            if case .popups(let count, let site, _) = notice.kind {
                UIAccessibility.post(notification: .announcement, argument: count == 1 ? "Blocked a pop-up from \(site)" : "Blocked \(count) pop-ups from \(site)")
            }
        }
        .onDisappear { model.stopZapper(); model.suspend() }
    }

    private var context: BrowserBarContext {
        BrowserBarContext(focusedAddress: $focusedAddress, present: present, showOverview: { showOverview() }, sitePopover: $sitePopover, drag: dragActions,
                          swipeTabs: swipeTabs)
    }

    private func paneBar(_ tab: UUID, style: BrowserPageBar.Style) -> some View {
        BrowserPaneBar(model: model, tab: tab, style: style, context: context).id(tab)
    }

    private var dragSpring: Animation { Design.Motion.resolved(Design.Motion.lift) }

    private var tabDisplacements: [UUID: CGFloat] {
        let tabs = model.tabs
        guard let drag = tabDrag, !drag.item.fromAddress, let insertion, tabs.indices.contains(insertion),
              let source = tabs.firstIndex(where: { $0.id == drag.item.tab }),
              let frame = frozenTabFrames[drag.item.tab] else { return [:] }
        let distance = frame.width + 5
        let low = min(source, insertion), high = max(source, insertion)
        return Dictionary(uniqueKeysWithValues: (low...high).compactMap { index in
            index == source ? nil : (tabs[index].id, source < insertion ? -distance : distance)
        })
    }

    private func insertionIndex(at point: CGPoint, for item: BrowserTabDrag) -> Int? {
        guard !item.fromAddress, stripFrame.insetBy(dx: 0, dy: -9).contains(point) else { return nil }
        let targets = model.tabs.filter { $0.id != item.tab }
        let frames = frozenTabFrames.isEmpty ? tabFrames : frozenTabFrames
        guard let best = targets.enumerated().filter({ entry in
            frames[entry.element.id].map { $0.intersects(stripFrame) } ?? false
        }).min(by: { a, b in
            abs((frames[a.element.id]?.midX ?? 0) - point.x) < abs((frames[b.element.id]?.midX ?? 0) - point.x)
        }), let frame = frames[best.element.id] else { return nil }
        return best.offset + (point.x >= frame.midX ? 1 : 0)
    }

    private func dropSide(at point: CGPoint, for item: BrowserTabDrag) -> Bool? {
        guard !item.fromAddress, pageFrame.width >= 610,
              pageFrame.contains(point), point.y > pageFrame.minY + topBarHeight + (model.split == nil ? 0 : paneBarHeight) else { return nil }
        return point.x < pageFrame.midX
    }

    private var dragActions: BrowserDragActions {
        BrowserDragActions(update: { item, point in
            guard model.ownsDrag(item) else { return }
            if tabDrag == nil {
                frozenTabFrames = tabFrames
                focusedAddress = nil
                bubble = nil
                model.captureNow(item.tab)
                withAnimation(dragSpring) { tabDrag = (item, point) }
                if !reduceMotion { UISelectionFeedbackGenerator().selectionChanged() }
            } else {
                tabDrag = (item, point)
            }
            let next = insertionIndex(at: point, for: item)
            let side = dropSide(at: point, for: item)
            if insertion != next || splitPreview != side {
                withAnimation(dragSpring) { insertion = next; splitPreview = side }
                if side != nil { UISelectionFeedbackGenerator().selectionChanged() }
            }
        }, finish: finishDrag, cancel: { item in
            if tabDrag?.item.tab == item.tab { withAnimation(dragSpring) { clearDrag() } }
        })
    }

    private func clearDrag() {
        tabDrag = nil
        insertion = nil
        splitPreview = nil
        frozenTabFrames = [:]
    }

    private func finishDrag(_ item: BrowserTabDrag, at point: CGPoint) {
        let target = insertionIndex(at: point, for: item)
        let side = dropSide(at: point, for: item)
        let returning = item.fromAddress && stripFrame.insetBy(dx: 0, dy: -9).contains(point)
        withAnimation(dragSpring) {
            clearDrag()
            guard model.ownsDrag(item) else { return }
            if returning { _ = model.returnPane(item) }
            else if let side { _ = model.placeTab(item.tab, leading: side) }
            else if let target, let source = model.tabs.firstIndex(where: { $0.id == item.tab }), source != target {
                model.moveTabs(from: IndexSet(integer: source), to: target > source ? target + 1 : target)
            }
        }
    }

    // MARK: Panes

    private func pageArea(_ split: BrowserSplit?, width: CGFloat, visibility: Double) -> some View {
        let share = dragShare ?? split?.share ?? 0.5
        let leadingWidth = width * share
        let ids = split.map { [$0.leading, $0.trailing] } ?? [model.selectedTab]
        let pageInset = topBarHeight + (split == nil ? 0 : paneBarHeight)
        return HStack(spacing: 0) {
            ForEach(ids, id: \.self) { tab in
                BrowserPaneContent(model: model, tab: tab, focusAddress: { focusedAddress = tab }, present: present,
                                   topInset: pageInset, visibleInset: pageInset * visibility)
                    .overlay(alignment: .top) {
                        if split != nil {
                            BrowserChromeReveal(visibility: visibility, measured: { paneBarHeight = $0 }) {
                                paneBar(tab, style: .split).background(.bar)
                            }
                            .offset(y: topBarHeight * visibility)
                        }
                    }
                    .frame(width: split == nil ? width : tab == split?.leading ? leadingWidth : width - leadingWidth)
                    .transition(paneTransition(tab, split: split))
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(split == nil ? "Web page" : tab == model.selectedTab ? "Focused pane" : "Other pane")
            }
        }
        .frame(maxHeight: .infinity)
        .offset(x: tabSwipe.map { $0.landed ? 0 : $0.x } ?? 0)
        .overlay(alignment: .topLeading) { swipedPage(width: width, inset: pageInset * visibility) }
        .contentShape(Rectangle())
        .motion(value: model.selectedSession.uuidString + ids.map(\.uuidString).joined())
        .overlay(alignment: .leading) {
            if split != nil {
                splitHandle(width: width, share: share)
                    .padding(.top, topBarHeight * visibility)
                    .offset(x: leadingWidth - 11)
                    .transition(.opacity)
            }
        }
        .scaleEffect(split == nil && splitPreview != nil && !reduceMotion ? 0.93 : 1, anchor: splitPreview == true ? .trailing : .leading)
        .offset(x: split == nil && !reduceMotion ? (splitPreview.map { $0 ? width * 0.11 : -width * 0.11 } ?? 0) : 0)
        .overlay {
            if let splitPreview, let drag = tabDrag, let tab = model.tab(drag.item.tab) {
                HStack(spacing: 6) {
                    if !splitPreview { Spacer(minLength: 0) }
                    splitTarget(tab, leading: splitPreview)
                        .frame(width: width * 0.46)
                    if splitPreview { Spacer(minLength: 0) }
                }
                .padding(.horizontal, 10)
                .padding(.top, pageInset * visibility + 10)
                .padding(.bottom, 10)
                .arrives(scale: 0.93, anchor: splitPreview ? .leading : .trailing)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .onGeometryChange(for: CGRect.self) { proxy in
            // Measure the stationary drop region, independent of the preview transform.
            proxy.frame(in: .named("browserDrag"))
        } action: { frame in
            if splitPreview == nil { pageFrame = frame }
        }
    }

    /// One pane: pages change places in the direction of the tab strip. Two: a pane joins from its side.
    private func paneTransition(_ tab: UUID, split: BrowserSplit?) -> AnyTransition {
        guard let split, !model.pageCourse.replacing else { return AnyTransition(PageSwitch(course: model.pageCourse)) }
        let leading = tab == split.leading
        return AnyTransition(PageJoin(leading: leading))
    }

    /// Where a tab's page shows, below the bars, in the browser's space.
    private func pageRect(_ tab: UUID, width: CGFloat, share: Double) -> CGRect {
        let top = topBarHeight * model.barVisibility, height = max(1, pageFrame.height - top)
        guard let split = model.split, width >= 610 else { return CGRect(x: 0, y: top, width: width, height: height) }
        let inset = top + paneBarHeight * model.barVisibility, leading = width * share
        return split.leading == tab
            ? CGRect(x: 0, y: inset, width: leading, height: max(1, pageFrame.height - inset))
            : CGRect(x: leading, y: inset, width: width - leading, height: max(1, pageFrame.height - inset))
    }

    // MARK: Swiping between tabs

    private static let pageGap: CGFloat = 14
    private var pageSwitch: PageCourse { model.pageCourse }

    /// A sideways swipe on the address pulls the neighbouring tab in, following the finger.
    private func swipeTabs(_ tab: UUID, _ phase: TabSwipePhase) {
        let width = max(1, pageFrame.width)
        switch phase {
        case .moved(let x):
            guard model.split == nil, !reduceMotion else { return }
            if tabSwipe == nil { model.captureNow(tab) }
            guard tabSwipe?.settling != true else { return }
            let neighbour = model.adjacentTab(tab, forward: x < 0)
            // With no other tab the page only gives a little.
            tabSwipe = TabSwipe(x: neighbour == nil ? x / 5 : x, neighbour: neighbour)
        case .ended(let x, let velocity):
            guard tabSwipe?.settling != true else { return }
            let neighbour = model.adjacentTab(tab, forward: x < 0)
            let commit = neighbour != nil && (abs(x + velocity * 0.2) > width * 0.35 || (abs(x) > 50 && abs(velocity) > 260)) && x * velocity >= -1
            guard tabSwipe != nil else {
                if let neighbour, abs(x) > 50 { model.selectTab(neighbour) }
                return
            }
            guard commit, let neighbour else { settleTabs(); return }
            tabSwipe?.settling = true
            Design.Motion.run(Design.Motion.move) { tabSwipe?.x = x < 0 ? -width - Self.pageGap : width + Self.pageGap } then: {
                var quiet = Transaction()
                quiet.disablesAnimations = true
                withTransaction(quiet) {
                    pageSwitch.still = true
                    model.selectTab(neighbour)
                    tabSwipe = TabSwipe(x: 0, neighbour: neighbour, settling: true, landed: true)
                }
                // The picture stays a moment while the page itself comes to life under it.
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(140)) {
                    pageSwitch.still = false
                    withAnimation(Design.Motion.fade) { tabSwipe = nil }
                }
            }
        case .cancelled: settleTabs()
        }
    }

    private func settleTabs() {
        guard tabSwipe != nil else { return }
        tabSwipe?.settling = true
        Design.Motion.run(Design.Motion.move) { tabSwipe?.x = 0 } then: { if tabSwipe?.landed != true { tabSwipe = nil } }
    }

    @ViewBuilder private func swipedPage(width: CGFloat, inset: CGFloat) -> some View {
        if let swipe = tabSwipe, let id = swipe.neighbour, let tab = model.tab(id) {
            TabPicture(model: model, snapshots: model.snapshots, tab: tab)
                .frame(width: width)
                .padding(.top, inset)
                .offset(x: swipe.landed ? 0 : swipe.x + (swipe.x < 0 ? width + Self.pageGap : -width - Self.pageGap))
                .allowsHitTesting(false).accessibilityHidden(true)
                .transition(.opacity)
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
                withAnimation(dragSpring) {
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

    private func present(_ destination: BrowserPanel) {
        focusedAddress = nil
        model.error = nil
        if destination == .media { model.scanMedia() }
        if destination.floating {
            bubble = bubble == destination ? nil : destination
        } else {
            bubble = nil
            sheet = destination
        }
    }

    private func showOverview(group: UUID? = nil) {
        guard overview == nil else { return }
        focusedAddress = nil
        bubble = nil
        let picture = model.captureNow(model.selectedTab)
        for id in model.visibleTabs where id != model.selectedTab { model.captureNow(id) }
        overview = OverviewRequest(tab: model.selectedTab, picture: picture, group: group)
    }

    @ViewBuilder private func panelView(_ panel: BrowserPanel, close: @escaping () -> Void) -> some View {
        switch panel {
        case .sessions: BrowserSessionsPanel(model: model, close: close)
        case .bookmarks: BrowserBookmarksPanel(model: model, close: close)
        case .history: BrowserHistoryPanel(model: model, close: close)
        case .settings: BrowserSettingsPanel(model: model, close: close)
        case .addBookmark: BookmarkEditor(model: model, close: close)
        case .clearData: BrowsingDataView(model: model, close: close)
        case .images: PageImagesPanel(model: model, close: close) { close(); present(.downloads) }
        case .media: BrowserMediaPanel(model: model, showDownloads: { present(.downloads) })
        case .downloads:
            if let center = model.downloads { DownloadsView(center: center, browser: model) }
        }
    }

    private func dismiss() {
        model.error = nil
        sheet = nil
    }
}

/// The tab overview as it was asked for: the page it grows out of, and the group to show.
struct OverviewRequest: Identifiable {
    let id = UUID()
    let tab: UUID
    let picture: UIImage?
    var group: UUID?
}

/// A swipe on the address bar between tabs.
enum TabSwipePhase { case moved(CGFloat), ended(CGFloat, velocity: CGFloat), cancelled }

private struct TabSwipe {
    var x: CGFloat
    var neighbour: UUID?
    var settling = false
    /// The other tab is selected; its picture only covers it until it has drawn itself.
    var landed = false
}

/// Which way pages trade places. Read while the transition runs: a view on its way out no longer gets
/// new values of its own.
@MainActor final class PageCourse {
    /// The chosen tab lies to the right in the strip.
    var forward = true
    /// The finger already moved the pages.
    var still = false
    /// A split pane shows another tab (rather than opening or closing).
    var replacing = false
}

/// Pages of one pane trading places: the old one leaves the way the strip moves, the new one follows.
private struct PageSwitch: Transition {
    let course: PageCourse

    func body(content: Content, phase: TransitionPhase) -> some View {
        let distance: CGFloat = course.still ? 0 : course.forward ? 64 : -64
        content
            .offset(x: phase == .willAppear ? distance : phase == .didDisappear ? -distance : 0)
            .opacity(phase.isIdentity || course.still ? 1 : 0)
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
    var visibleInset: CGFloat = 0

    var body: some View {
        let start = model.showsStartPage(tab)
        let focused = tab == model.selectedTab
        ZStack {
            if let web = model.liveWebView(tab) {
                WebSurface(view: web, topInset: topInset, visibleInset: visibleInset)
                    .opacity(start || model.readerArticles[tab] != nil ? 0 : 1)
                    .accessibilityHidden(start || model.readerArticles[tab] != nil)
            }
            if start {
                BrowserStartPage(model: model, tab: tab, focusAddress: focusAddress, present: present)
                    .padding(.top, topInset)
                    .arrives(scale: 1.015)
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
            .padding(.horizontal, 12).padding(.top, 10 + visibleInset)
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

private struct BrowserChromeReveal<Content: View>: View {
    let visibility: Double
    var measured: (CGFloat) -> Void
    @ViewBuilder var content: Content
    @State private var height = 0.0

    var body: some View {
        content.fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: Double.self) { $0.size.height } action: { height = $0; measured($0) }
            .frame(height: height * visibility, alignment: .bottom)
            .clipped()
            .opacity(visibility > 0 ? 1 : 0)
            .allowsHitTesting(visibility > 0.95)
            .accessibilityHidden(visibility == 0)
    }
}

struct WebSurface: UIViewRepresentable {
    let view: WKWebView
    var topInset: CGFloat = 0
    var visibleInset: CGFloat = 0

    func makeUIView(context: Context) -> WebPageContainer { WebPageContainer() }

    func updateUIView(_ container: WebPageContainer, context: Context) {
        container.show(view)
        let scroll = view.scrollView
        // Fixed WKWebView frame and scroll margins keep the document under the finger. Tell
        // WebKit separately where the visible bar ends so sticky page controls remain reachable.
        let full = UIEdgeInsets(top: topInset, left: 0, bottom: 0, right: 0)
        if view.maximumViewportInset != full, view.window != nil {
            view.setMinimumViewportInset(.zero, maximumViewportInset: full)
        }
        if scroll.contentInset.top != topInset || scroll.contentInsetAdjustmentBehavior != .never {
            let atTop = scroll.contentOffset.y + scroll.adjustedContentInset.top <= 2
            scroll.contentInsetAdjustmentBehavior = .never
            scroll.contentInset.top = topInset
            if atTop { scroll.contentOffset.y = -topInset }
        }
        let visible = (visibleInset * 2).rounded() / 2
        if view.obscuredContentInsets.top != visible {
            view.obscuredContentInsets = UIEdgeInsets(top: visible, left: 0, bottom: 0, right: 0)
            scroll.verticalScrollIndicatorInsets.top = visible
        }
    }
}

/// Keyboard shortcuts for the browser (hidden buttons; each also has a visible control).
private struct BrowserKeyCommands: View {
    @ObservedObject var model: BrowserModel
    var focusAddress: () -> Void
    var present: (BrowserPanel) -> Void
    var showOverview: () -> Void
    var siteControls: () -> Void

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
            Button("Add to Favorites") { model.toggleBookmark() }.keyboardShortcut("d", modifiers: .command)
            Button("Bookmarks") { present(.bookmarks) }.keyboardShortcut("b", modifiers: [.command, .option])
            Button("History") { present(.history) }.keyboardShortcut("y", modifiers: .command)
            Button("Tab Overview", action: showOverview).keyboardShortcut("\\", modifiers: [.command, .shift])
            Button("Reader") { model.toggleReader() }.keyboardShortcut("r", modifiers: [.command, .shift])
            Button("Site Controls", action: siteControls).keyboardShortcut(",", modifiers: [.command, .shift])
            Button("Zoom In") { model.zoom(larger: true) }.keyboardShortcut("+", modifiers: .command)
            Button("Zoom Out") { model.zoom(larger: false) }.keyboardShortcut("-", modifiers: .command)
            Button("Actual Size") { model.zoom(reset: true) }.keyboardShortcut("0", modifiers: .command)
            Button("Next Tab") { if let next = model.adjacentTab(model.selectedTab, forward: true) { model.selectTab(next) } }.keyboardShortcut(.tab, modifiers: .control)
            Button("Previous Tab") { if let next = model.adjacentTab(model.selectedTab, forward: false) { model.selectTab(next) } }.keyboardShortcut(.tab, modifiers: [.control, .shift])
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
