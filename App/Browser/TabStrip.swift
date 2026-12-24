import SwiftUI
import UIKit
import FileManagerCore

/// The tabs between the window's corners: pinned ones as circles, then all others joined in one long capsule. They share
/// its width; those that do not fit are scrolled to and are cut by its round ends. The open tab is a lighter capsule in
/// it that never leaves (`BrowserTabStripLayout`). The + at its end is `BrowserNewTabCorner`, which lies over the room
/// kept here.
struct BrowserTabStrip: View {
    static let height: CGFloat = 44, room: CGFloat = 3
    @ObservedObject var model: BrowserModel
    @ObservedObject var lift: TabLift
    let style: BrowserPageBar.Style
    let context: BrowserBarContext
    @State private var position = ScrollPosition(edge: .leading)
    @State private var scrolled = StripOffset()
    @Namespace private var space

    var body: some View {
        CornerBar(spacing: Design.Space.xs) {
            GeometryReader { place in
                let pins = model.pinnedTabs, width = BrowserTabPins.width(pins.count, room: place.size.width)
                HStack(spacing: BrowserTabPins.gap) {
                    if !pins.isEmpty { pinned(pins).frame(width: width).transition(.opacity) }
                    GeometryReader { room in
                        let tabs = model.stripTabs
                        strip(tabs, BrowserTabStripLayout(count: tabs.count, selected: tabs.firstIndex { $0.id == model.selectedTab }, viewport: room.size.width))
                    }
                    .frame(height: Self.height)
                    .background { Capsule().fill(Design.fill) }
                    .clipShape(Capsule())
                }
                .motion(value: pins.map(\.id))
            }
            .frame(height: Self.height)
            if style == .compact || style == .split { BrowserSessionMenu(model: model, compact: true, present: context.present) }
            if style == .split, let center = model.downloads {
                DownloadsButton(center: center) { context.present(.downloads) }.modifier(BrowserPanelPopover(context: context, panel: .downloads, tab: model.selectedTab))
            }
            BrowserNewTabRoom()
        }
        .buttonStyle(.press)
    }

    // MARK: Pinned

    private func pinned(_ tabs: [BrowserTab]) -> some View {
        let carried = carried(in: tabs), step = CGFloat(BrowserTabPins.side + BrowserTabPins.gap)
        return ScrollView(.horizontal) {
            HStack(spacing: BrowserTabPins.gap) {
                ForEach(Array(tabs.enumerated()), id: \.element.id) { index, tab in
                    BrowserPinnedChip(model, tab: tab) { lift.handle($0, model: model) }
                        .matchedGeometryEffect(id: tab.id, in: space, properties: .position)
                        .opacity(index == carried ? 0 : 1)
                        .offset(x: shift(index, carried: carried, by: step))
                        .arrives(scale: 0.7)
                }
            }
        }
        .scrollIndicators(.hidden).scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .onScrollGeometryChange(for: Double.self) { $0.contentOffset.x } action: { _, offset in lift.ruler.pinsOffset = offset }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { lift.ruler.pins = $0 }
        .accessibilityIdentifier("browser.pinnedTabs")
    }

    // MARK: The strip

    private func strip(_ tabs: [BrowserTab], _ layout: BrowserTabStripLayout) -> some View {
        let carried = carried(in: tabs), selected = model.selectedTab
        return ScrollView(.horizontal) {
            HStack(spacing: 0) {
                ForEach(Array(tabs.enumerated()), id: \.element.id) { index, tab in slot(index, tab: tab, tabs: tabs, carried: carried, layout: layout) }
            }
            .motion(value: tabs.map(\.id))
            // The light capsule grows at its new place while the neighbours glide aside.
            .motion(Design.Motion.quick, value: selected)
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .scrollPosition($position)
        .accessibilityIdentifier("browser.tabStrip")
        .onScrollGeometryChange(for: Double.self) { $0.contentOffset.x } action: { _, offset in
            lift.ruler.offset = offset; scrolled.x = offset
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { lift.ruler.frame = $0 }
        .onChange(of: layout, initial: true) { _, now in lift.ruler.layout = now }
        .onAppear {
            lift.ruler.scroll = { position.scrollTo(x: $0) }
            if let selected = layout.selected { position.scrollTo(x: layout.centering(selected)) }
        }
        .onDisappear { lift.ruler.stopDrift(); lift.ruler.scroll = { _ in } }
        .onChange(of: selected) { _, _ in show(layout) }
    }
    private func show(_ layout: BrowserTabStripLayout) {
        if let selected = layout.selected { Design.Motion.run { position.scrollTo(x: layout.centering(selected)) } }
    }

    private func carried(in tabs: [BrowserTab]) -> Int? {
        guard let held = lift.held, !held.item.fromAddress else { return nil }
        return tabs.firstIndex { $0.id == held.item.tab }
    }

    /// One tab's place: its own in the row; the open one is held at the ends of the strip.
    private func slot(_ index: Int, tab: BrowserTab, tabs: [BrowserTab], carried: Int?, layout: BrowserTabStripLayout) -> some View {
        let open = tab.id == model.selectedTab, visible = model.visibleTabs
        // A fine line between two tabs that have no plate of their own.
        let parted = index > 0 && carried == nil && !visible.contains(tab.id) && !visible.contains(tabs[index - 1].id)
        return StripSlot(layout: layout, index: index, scrolled: open ? scrolled : nil) { small in
            BrowserTabChip(model, tab: tab, small: small, reveal: { show(layout) }) { lift.handle($0, model: model) }
        }
        .matchedGeometryEffect(id: tab.id, in: space, properties: .position)
        .frame(width: layout.width(index), height: Self.height, alignment: .leading)
        .opacity(index == carried ? 0 : 1)
        .overlay(alignment: .leading) { Capsule().fill(Design.hairline).frame(width: 1, height: 18).opacity(parted ? 1 : 0).allowsHitTesting(false).motion(Design.Motion.quick, value: parted) }
        .visualEffect { content, proxy in
            let x: CGFloat = proxy.frame(in: .scrollView(axis: .horizontal)).minX
            let place: CGFloat = layout.place(index, at: x).x
            return content.offset(x: place - x)
        }
        .offset(x: shift(index, carried: carried, by: carried.map { layout.width($0) } ?? 0))
        .zIndex(open ? 1 : 0)
        .arrives(y: 10, scale: 0.8, anchor: .bottom)
    }

    /// The other tabs make room where the carried one would go.
    private func shift(_ index: Int, carried: Int?, by step: CGFloat) -> CGFloat {
        guard let carried, let slot = lift.slot, index != carried else { return 0 }
        if carried < slot { return index > carried && index <= slot ? -step : 0 }
        return index >= slot && index < carried ? step : 0
    }
}

/// How far the strip is scrolled. Only the open tab follows it, which gets narrower at the ends.
@MainActor @Observable private final class StripOffset { var x = 0.0 }

private struct StripSlot<Chip: View>: View {
    let layout: BrowserTabStripLayout
    let index: Int
    /// Nil for tabs that only scroll.
    let scrolled: StripOffset?
    /// With only the icon and the title.
    @ViewBuilder let chip: (Bool) -> Chip
    var body: some View {
        let width = scrolled.map { layout.place(index, offset: $0.x).width } ?? layout.width(index)
        chip(scrolled != nil && width < layout.active - 1 && width < 150).frame(width: width, height: BrowserTabStrip.height)
    }
}

/// A pinned tab: a circle with the website's icon, its sound and its loading.
struct BrowserPinnedChip: View {
    private let model: BrowserModel
    private let tab: BrowserTab
    private let hold: (TabHold) -> Bool
    init(_ model: BrowserModel, tab: BrowserTab, hold: @escaping (TabHold) -> Bool = { _ in false }) { self.model = model; self.tab = tab; self.hold = hold }
    var body: some View {
        let page = model.page(tab.id), selected = tab.id == model.selectedTab
        let sound = page.muted ? "Muted" : page.audible ? "Playing sound" : ""
        Button(action: choose) { face(page, selected: selected) }
            .buttonStyle(.press)
            .accessibilityLabel(tab.title + ", pinned tab").accessibilityValue(sound)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("browser.pinnedTab")
            .accessibilityAction(named: "Unpin Tab") { model.setPinned(false, for: tab.id) }
            .accessibilityAction(named: "Close Tab") { model.closeTab(tab.id) }
            .overlay { touch.accessibilityHidden(true) }
            .motion(Design.Motion.quick, value: selected)
            .motion(Design.Motion.fade, value: page.loading)
            .motion(Design.Motion.quick, value: sound)
    }
    private var touch: some View {
        TabTouch(item: BrowserTabDrag(owner: model.tabDragToken, session: model.selectedSession, tab: tab.id), select: choose, hold: hold)
    }
    private func face(_ page: BrowserPageState, selected: Bool) -> some View {
        let side = CGFloat(BrowserTabPins.side)
        return ZStack {
            Circle().fill(Design.fill)
            TabPlate(tint: nil, selected: selected, visible: model.visibleTabs.contains(tab.id)).padding(-BrowserTabStrip.room)
            SiteIcon(icons: model.icons, address: tab.address, title: tab.title, size: 20).frame(width: 20, height: 20)
            if page.loading { ProgressRing(value: page.progress, size: 40).transition(.opacity) }
        }
        .overlay(alignment: .bottomTrailing) { if page.audible || page.muted { sign(muted: page.muted) } }
        .frame(width: side, height: side).contentShape(Circle())
    }
    private func sign(muted: Bool) -> some View {
        TabSoundSign(muted: muted).scaleEffect(0.72).frame(width: 18, height: 18).background(Design.panel, in: Circle()).arrives(scale: 0.5)
    }
    private func choose() { if model.selectedTab == tab.id { model.scrollToTop(tab.id) } else { model.selectTab(tab.id) } }
}

/// One tab. Its place in the browser comes as values; what its page is doing it reads itself, so sound or loading in one
/// tab redraws that tab alone.
struct BrowserTabChip: View {
    private enum Side { case left, right }
    private let model: BrowserModel
    private let tab: BrowserTab
    private let selected: Bool
    private let visible: Bool
    private let side: Side?
    private let tint: Color?
    private let hold: (TabHold) -> Bool
    /// Held at an end of the strip: only icon and title. A tap brings it back into full view.
    private let small: Bool
    private let reveal: () -> Void
    @State private var hovering = false

    init(_ model: BrowserModel, tab: BrowserTab, small: Bool = false, reveal: @escaping () -> Void = {}, hold: @escaping (TabHold) -> Bool = { _ in false }) {
        self.model = model; self.tab = tab; self.hold = hold; self.small = small; self.reveal = reveal
        selected = tab.id == model.selectedTab
        visible = model.visibleTabs.contains(tab.id)
        side = visible ? model.split.map { $0.leading == tab.id ? .left : .right } : nil
        tint = model.group(tab.group)?.tint.color
    }

    var body: some View {
        let page = model.page(tab.id), sounding = (page.audible || page.muted) && !small, closes = (visible || hovering) && !small
        HStack(spacing: 0) {
            if closes { closeButton.arrives(scale: 0.5) }
            Button(action: choose) { face(loading: page.loading, tight: closes, sounding: sounding) }
                .accessibilityLabel(tab.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("browser.tab")
                .accessibilityAction(named: "Close") { model.closeTab(tab.id) }
                .overlay { touch(sounding: sounding, closes: closes).accessibilityHidden(true) }
            if sounding { soundButton(muted: page.muted).arrives(scale: 0.5) }
        }
        .buttonStyle(.press)
        .background { TabPlate(tint: tint, selected: selected, visible: visible) }
        .overlay(alignment: .bottom) {
            // Along the lower edge of the light capsule.
            if visible { LoadingLine(page: page).padding(.horizontal, BrowserTabStrip.room).padding(.bottom, BrowserTabStrip.room) }
        }
        .overlay(alignment: .bottom) {
            if let tint { Capsule().fill(tint).frame(height: 2.5).padding(.horizontal, Design.Space.xl).padding(.bottom, BrowserTabStrip.room).allowsHitTesting(false).transition(.opacity) }
        }
        .clipShape(Capsule())
        .motion(Design.Motion.quick, value: tint)
        .motion(Design.Motion.quick, value: selected)
        .motion(Design.Motion.quick, value: visible)
        .motion(Design.Motion.quick, value: closes)
        .motion(Design.Motion.quick, value: sounding)
        .onHover { hovering = $0 }
    }

    private func face(loading: Bool, tight: Bool, sounding: Bool) -> some View {
        HStack(spacing: 7) {
            if let side {
                Image(systemName: side == .left ? "rectangle.lefthalf.filled" : "rectangle.righthalf.filled")
                    .font(.caption.weight(.medium)).foregroundStyle(selected ? Color.primary : Color.secondary)
                    .accessibilityLabel(side == .left ? "Left pane" : "Right pane")
            }
            // The page on screen shows its loading as a line under the bars; only a tab in the background needs a sign of its own.
            SiteIcon(icons: model.icons, address: tab.address, title: tab.title, size: 16).opacity(loading && !visible ? 0.35 : 1)
                .frame(width: 16, height: 16)
                .motion(Design.Motion.fade, value: loading)
            FadingTitle(text: tab.title).font(.subheadline.weight(selected ? .semibold : .regular)).foregroundStyle(visible ? Color.primary : Color.secondary)
                .contentTransition(.opacity)
        }
        // The title stands in the middle; opposite the round x the same room stays free.
        .padding(.leading, tight ? 0 : Design.Space.m).padding(.trailing, sounding ? 0 : tight ? Self.closeWidth / 2 : Design.Space.m)
        .frame(maxWidth: .infinity, minHeight: BrowserTabStrip.height)
        .contentShape(Rectangle())
        .motion(Design.Motion.fade, value: tab.title)
    }

    private func touch(sounding: Bool, closes: Bool) -> some View {
        TabTouch(item: BrowserTabDrag(owner: model.tabDragToken, session: model.selectedSession, tab: tab.id), select: choose) { report in
            // The whole tab is picked up, not only the part with the title.
            var report = report
            let close = closes ? Self.closeWidth : 0
            report.frame.size.width += (sounding ? Self.soundWidth : 0) + close
            report.frame.origin.x -= close
            return hold(report)
        }
    }

    private static let soundWidth: CGFloat = 36, closeWidth: CGFloat = 40

    private func soundButton(muted: Bool) -> some View {
        Button { Haptics.select(); model.toggleMute(tab.id) } label: {
            TabSoundSign(muted: muted).frame(width: Self.soundWidth, height: BrowserTabStrip.height).contentShape(Rectangle())
        }
        .accessibilityLabel(muted ? "Unmute \(tab.title)" : "Mute \(tab.title)").accessibilityIdentifier("browser.tab.sound")
    }

    private var closeButton: some View {
        Button { model.closeTab(tab.id) } label: {
            Image(systemName: "xmark").font(.caption.weight(.bold)).foregroundStyle(.secondary)
                .frame(width: 24, height: 24).background(Design.fill, in: Circle())
                .frame(width: Self.closeWidth, height: BrowserTabStrip.height).contentShape(Rectangle())
        }
        .accessibilityLabel("Close \(tab.title)").accessibilityIdentifier("browser.tab.close")
    }

    /// A tap on the open tab takes its page back to the top.
    private func choose() { if small { reveal() } else if selected { model.scrollToTop(tab.id) } else { model.selectTab(tab.id) } }
}

/// One line that fades out at its end instead of ending in dots; in the middle when there is room.
private struct FadingTitle: View {
    let text: String
    var body: some View {
        ViewThatFits(in: .horizontal) {
            Text(text).lineLimit(1).fixedSize()
            Color.clear.frame(maxWidth: .infinity, minHeight: 24, maxHeight: 24)
                .overlay(alignment: .leading) { Text(text).lineLimit(1).fixedSize() }
                .clipped()
                .mask { LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.78), .init(color: .clear, location: 1)], startPoint: .leading, endPoint: .trailing) }
        }
    }
}

/// The lighter capsule of the open tab (of both, side by side) in the strip's own. Opaque: at the ends of the strip the
/// others pass beneath it. A tab of a group carries its color.
private struct TabPlate: View {
    let tint: Color?
    let selected: Bool
    let visible: Bool
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let shape = Capsule()
        ZStack {
            shape.fill(Design.canvas)
            shape.fill(Design.Topic.calm.color.opacity(0.13))
            shape.fill(Design.fill)
            shape.fill(Color.white.opacity(scheme == .dark ? (selected ? 0.17 : 0.10) : (selected ? 1 : 0.6))).elevation(selected && scheme == .light ? .raised : .flat)
            if let tint { shape.fill(tint.opacity(0.16)) }
        }
        .scaleEffect(x: visible ? 1 : 0.7, y: visible ? 1 : 0.9)
        .opacity(visible ? 1 : 0)
        .padding(BrowserTabStrip.room)
    }
}

/// The bars of a sound that plays; still while muted.
private struct TabSoundSign: View {
    let muted: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        Image(systemName: muted ? "speaker.slash.fill" : "waveform").font(.footnote.weight(.semibold))
            .contentTransition(.symbolEffect(.replace))
            .symbolEffect(.variableColor.iterative, options: .repeating, isActive: !muted && !reduceMotion && !EndlessMotion.still)
            .foregroundStyle(muted ? Color.secondary : Design.accent)
    }
}
