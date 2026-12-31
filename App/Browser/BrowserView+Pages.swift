import SwiftUI
import FileManagerCore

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
            .allowsHitTesting(phase != .didDisappear)
    }
}

// MARK: Panes

extension BrowserView {
    func pageArea(_ split: BrowserSplit?, width: CGFloat, inset: CGFloat) -> some View {
        let share = dragShare ?? split?.share ?? 0.5
        let leadingWidth = width * share
        let preview = lift.leading
        return panes(split, width: width, leadingWidth: leadingWidth, inset: inset)
            .frame(maxHeight: .infinity)
            .offset(x: tabSwipe?.x ?? 0)
            .overlay(alignment: .topLeading) { swipedPage(width: width, inset: inset) }
            .contentShape(Rectangle())
            .motion(value: split != nil)
            .overlay(alignment: .leading) {
                if split != nil {
                    HStack(spacing: 0) {
                        Color.clear.frame(width: max(0, leadingWidth - 11)).allowsHitTesting(false)
                        splitHandle(width: width, share: share)
                        Spacer(minLength: 0)
                    }
                    .modifier(BrowserBarRoom(bars: model.bars, height: topBarHeight))
                        .transition(.opacity)
                }
            }
            .scaleEffect(split == nil && preview != nil && !reduceMotion ? 0.93 : 1, anchor: preview == true ? .trailing : .leading)
            .offset(x: split == nil && !reduceMotion ? (preview.map { $0 ? width * 0.11 : -width * 0.11 } ?? 0) : 0)
            .overlay { carriedTarget(width: width, inset: inset) }
    }

    private func panes(_ split: BrowserSplit?, width: CGFloat, leadingWidth: CGFloat, inset: CGFloat) -> some View {
        let ids = split.map { [$0.leading, $0.trailing] } ?? [model.selectedTab]
        return HStack(spacing: 0) {
            ForEach(ids, id: \.self) { tab in
                BrowserPaneContent(model: model, tab: tab, focusAddress: { focusedAddress = tab }, present: present, topInset: inset)
                    // It runs along the open tab; while the bars are away, along the top of the page.
                    .overlay(alignment: .top) { LoadingLine(page: model.page(tab)).modifier(WithoutBars(bars: model.bars)) }
                    .overlay(alignment: .top) {
                        if split != nil {
                            BrowserBarReveal(bars: model.bars, distance: inset, measured: { paneBarHeight = $0 }) {
                                paneBar(tab, style: .split).background { BrowserBarPlate(tint: model.tint) }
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
    }

    /// Where a tab's page shows, below the bars, in the browser's space.
    func pageRect(_ tab: UUID, share: Double) -> CGRect {
        let visible = model.bars.visibility, top = topBarHeight * visible
        guard let split = model.split, size.width >= Self.roomy else { return CGRect(x: 0, y: top, width: size.width, height: max(1, size.height - top)) }
        let inset = top + paneBarHeight * visible, leading = size.width * share, height = max(1, size.height - inset)
        let first = split.leading == tab, part = first ? leading : size.width - leading
        return CGRect(x: BrowserTabAxis.physicalStart(first ? 0 : leading, width: part, container: size.width, rtl: layoutDirection == .rightToLeft),
                      y: inset, width: part, height: height)
    }

    // MARK: A tab held over the page

    @ViewBuilder private func carriedTarget(width: CGFloat, inset: CGFloat) -> some View {
        if let preview = lift.leading, let held = lift.held, let tab = model.tab(held.item.tab) {
            HStack(spacing: 0) {
                if !preview { Spacer(minLength: 0) }
                splitTarget(tab, leading: preview).frame(width: width * 0.46)
                if preview { Spacer(minLength: 0) }
            }
            .padding(.horizontal, Design.Space.s).padding(.top, inset + Design.Space.s).padding(.bottom, Design.Space.s)
            .id(preview)
            .arrives(x: preview ? -60 : 60, scale: 0.92, anchor: preview ? .leading : .trailing)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private func splitTarget(_ tab: BrowserTab, leading: Bool) -> some View {
        let shape = RoundedRectangle.rounded(Design.Radius.panel)
        return ZStack {
            PageBackground(tint: Design.accent)
            if let image = model.snapshots.images[tab.id] {
                GeometryReader { geometry in
                    Image(uiImage: image).resizable().scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .clipped()
                }
                .opacity(0.55)
            }
            Label(leading == (layoutDirection == .leftToRight) ? "Open on Left" : "Open on Right", systemImage: leading ? "rectangle.leadinghalf.inset.filled" : "rectangle.trailinghalf.inset.filled")
                .font(.headline)
                .padding(.horizontal, Design.Space.l).padding(.vertical, Design.Space.m)
                .floatingGlass()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(shape)
        .overlay { shape.strokeBorder(Design.accent, lineWidth: 2.5) }
        .elevation(.lifted)
    }

    // MARK: The divider

    private func splitHandle(width: CGFloat, share: Double) -> some View {
        Rectangle().fill(Design.hairline).frame(width: 1)
            .frame(width: 22)
            .overlay {
                Capsule().fill(dragShare == nil ? Color.secondary : Design.accent).frame(width: dragShare == nil ? 5 : 7, height: dragShare == nil ? 44 : 64)
                    .motion(Design.Motion.quick, value: dragShare == nil)
            }
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { Design.Motion.run { model.setSplitShare(0.5, final: true) } }
            .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global).updating($dividing) { _, now, _ in now = true }.onChanged { value in
                let start = model.split?.share ?? 0.5
                let logical = layoutDirection == .rightToLeft ? -value.translation.width : value.translation.width
                let wanted = min(1, max(0, start + logical / max(1, width)))
                // The middle holds on a little, with a tick when the panes become equal.
                let next = abs(wanted - 0.5) < 0.012 ? 0.5 : wanted
                if next == 0.5, let dragShare, dragShare != 0.5 { Haptics.select() }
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
            // The finger was taken away without an end: the panes keep what they had.
            .onChange(of: dividing) { _, now in if !now, dragShare != nil { Design.Motion.run(Design.Motion.lift) { dragShare = nil } } }
            .hoverEffect(.highlight)
            .accessibilityElement()
            .accessibilityLabel("Pane divider")
            .accessibilityValue(Format.percent(share))
            .accessibilityAdjustableAction { direction in
                model.setSplitShare(share + (direction == .increment ? 0.05 : -0.05), final: true)
            }
            .accessibilityIdentifier("browser.splitHandle")
    }

    // MARK: Swiping between tabs

    private static let pageGap: CGFloat = 14

    /// A sideways swipe on the address pulls the neighbouring tab in, following the finger.
    func swipeTabs(_ tab: UUID, _ phase: TabSwipePhase) {
        let width = max(1, size.width)
        guard model.browsingAvailable, model.selectedTab == tab, tabSwipe?.settling != true else { return }
        switch phase {
        case .moved(let x):
            guard model.split == nil, !reduceMotion else { return }
            let neighbour = model.adjacentTab(tab, forward: layoutDirection == .rightToLeft ? x > 0 : x < 0)
            // The outgoing pane is still live throughout the gesture. selectTab captures it once
            // on commit; a cancelled swipe should never render an extra full-screen snapshot.
            var swipe = tabSwipe ?? TabSwipe(profile: model.selectedSession, tab: tab)
            swipe.x = neighbour == nil ? Design.Motion.resisted(x, limit: 90) : x; swipe.neighbour = neighbour
            tabSwipe = swipe
        case .ended(let x, let velocity):
            let forward = layoutDirection == .rightToLeft ? x > 0 : x < 0, neighbour = model.adjacentTab(tab, forward: forward)
            guard let swipe = tabSwipe else {
                if model.split == nil, let neighbour, abs(x) > 50 { model.selectTab(neighbour) }
                return
            }
            tabSwipe?.settling = true
            let far = abs(Design.Motion.projected(x, velocity: velocity)) > width * 0.35, flick = abs(x) > 50 && abs(velocity) > 260
            guard let neighbour, far || flick, x * velocity >= -1 else {
                Design.Motion.release(velocity: velocity, distance: -swipe.x) { tabSwipe?.x = 0 } then: { if tabSwipe?.id == swipe.id { tabSwipe = nil } }
                return
            }
            let end = x < 0 ? -width - Self.pageGap : width + Self.pageGap
            Design.Motion.release(velocity: velocity, distance: end - swipe.x) { tabSwipe?.x = end } then: {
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
                    BrowserStartPage(model: model, tab: id, topInset: inset, still: true, focusAddress: {}, present: { _ in })
                } else { TabStill(model: model, snapshots: model.snapshots, tab: tab, inset: inset) }
            }
            .frame(width: width)
            .offset(x: swipe.x + (swipe.x < 0 ? width + Self.pageGap : -width - Self.pageGap))
            .allowsHitTesting(false).accessibilityHidden(true)
            .transition(.identity)
        }
    }
}
