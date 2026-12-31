import SwiftUI
import UIKit
import FileManagerCore

/// The tabs between the window's corners: pinned ones as circles, then all others, joined like in Safari. They lie on one
/// piece of tinted glass, parted by fine lines; pulled past its end the whole row gives way. Those that do not fit lie in a
/// stack at both ends, the next sliding over the one before. The open tab is a lighter bubble of glass that never leaves (`BrowserTabStripLayout`). The + at its end is `BrowserNewTabCorner`, which lies over the room
/// kept here.
struct BrowserTabStrip: View {
    static let height: CGFloat = 44, room: CGFloat = 3
    @ObservedObject var model: BrowserModel
    @ObservedObject var lift: TabLift
    let style: BrowserPageBar.Style
    let context: BrowserBarContext
    @State private var position = ScrollPosition(edge: .leading)
    @State private var scrolled = StripOffset()
    /// The tab in the middle lies on top; towards the ends each is under the one before it.
    @State private var middle = 0
    @State private var circles = ScrollPosition()
    @Environment(\.layoutDirection) private var direction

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
                    // No ground of its own: that belongs to the tabs and moves with them.
                    .clipShape(Capsule())
                }
                .motion(value: pins.map(\.id))
            }
            .frame(height: Self.height)
            if style == .compact || style == .split { BrowserSessionMenu(model: model, present: context.present) }
            if style == .split, let center = model.downloads {
                DownloadsButton(center: center) { context.present(.downloads) }.modifier(BrowserPanelPopover(context: context, panel: .downloads, tab: model.selectedTab))
            }
            BrowserNewTabRoom()
        }
        .buttonStyle(.press)
        .onChange(of: direction, initial: true) { _, now in lift.ruler.rightToLeft = now == .rightToLeft }
    }

    // MARK: Pinned

    private func pinned(_ tabs: [BrowserTab]) -> some View {
        let carried = carried(in: tabs), step = CGFloat(BrowserTabPins.side + BrowserTabPins.gap), rtl = direction == .rightToLeft
        return ScrollView(.horizontal) {
            HStack(spacing: BrowserTabPins.gap) {
                ForEach(Array(tabs.enumerated()), id: \.element.id) { index, tab in
                    BrowserPinnedChip(model, tab: tab) { lift.handle($0, model: model) }
                        .opacity(index == carried ? leftBehind : 1)
                        .offset(x: shift(index, carried: carried, by: rtl ? -step : step))
                        .arrives(scale: 0.7)
                }
            }
            .environment(\.layoutDirection, direction)
        }
        // The scroll surface has an explicit physical x-axis; its content keeps native RTL layout.
        .environment(\.layoutDirection, .leftToRight)
        .defaultScrollAnchor(rtl ? .trailing : .leading, for: .initialOffset)
        .scrollPosition($circles)
        // A tab just pinned is the last circle.
        .onChange(of: tabs.count) { old, now in if now > old { Design.Motion.run { circles.scrollTo(edge: rtl ? .leading : .trailing) } } }
        .scrollIndicators(.hidden).scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .onScrollGeometryChange(for: Double.self) { BrowserTabAxis.offset($0.contentOffset.x, maximum: max(0, $0.contentSize.width - $0.containerSize.width), rtl: rtl) } action: { _, offset in lift.ruler.pinsOffset = offset }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { lift.ruler.pins = $0 }
        .accessibilityIdentifier("browser.pinnedTabs")
    }

    // MARK: The strip

    private func strip(_ tabs: [BrowserTab], _ layout: BrowserTabStripLayout) -> some View {
        let carried = carried(in: tabs), selected = model.selectedTab, rtl = direction == .rightToLeft
        return ScrollView(.horizontal) {
            HStack(spacing: 0) {
                ForEach(Array(tabs.enumerated()), id: \.element.id) { index, tab in slot(index, tab: tab, tabs: tabs, carried: carried, layout: layout) }
            }
            // One ground under all of them, moving with them: no hole shows while tabs glide apart or one is lifted out.
            .background { if !tabs.isEmpty { StripGround() } }
            .padding(.leading, layout.lead)
            .environment(\.layoutDirection, direction)
            .motion(value: tabs.map(\.id))
            // The light capsule grows at its new place while the neighbours glide aside.
            .motion(Design.Motion.quick, value: selected)
        }
        .environment(\.layoutDirection, .leftToRight)
        .scrollIndicators(.hidden)
        // Gives under the finger also when all tabs fit.
        .scrollBounceBehavior(.always, axes: .horizontal)
        .scrollPosition($position)
        .accessibilityIdentifier("browser.tabStrip")
        .onScrollGeometryChange(for: Double.self) { BrowserTabAxis.offset($0.contentOffset.x, maximum: max(0, $0.contentSize.width - $0.containerSize.width), rtl: rtl) } action: { _, offset in
            lift.ruler.offset = offset; scrolled.x = offset
            let now = Int(max(0, (offset + layout.viewport / 2) / max(1, layout.width)))
            if now != middle { middle = now }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { lift.ruler.frame = $0 }
        .onChange(of: layout, initial: true) { _, now in lift.ruler.layout = now }
        .onAppear {
            lift.ruler.scroll = { [weak ruler = lift.ruler] logical in
                guard let ruler else { return }
                position.scrollTo(x: BrowserTabAxis.offset(logical, maximum: ruler.layout.furthest, rtl: ruler.rightToLeft))
            }
            position.scrollTo(x: BrowserTabAxis.offset(layout.selected.map(layout.centering) ?? 0, maximum: layout.furthest, rtl: rtl))
        }
        .onDisappear { lift.ruler.stopDrift(); lift.ruler.scroll = { _ in } }
        .onChange(of: selected) { _, _ in show(layout) }
    }
    private func show(_ layout: BrowserTabStripLayout) {
        if let selected = layout.selected { Design.Motion.run { position.scrollTo(x: BrowserTabAxis.offset(layout.centering(selected), maximum: layout.furthest, rtl: direction == .rightToLeft)) } }
    }

    private func carried(in tabs: [BrowserTab]) -> Int? {
        guard let held = lift.held, !held.item.fromAddress else { return nil }
        return tabs.firstIndex { $0.id == held.item.tab }
    }

    /// The carried tab's own place is empty while it goes along the row, and shows it faintly while it is elsewhere.
    /// Never quite nothing: its view still has the finger, and one that is hidden may hear no more of it.
    private var leftBehind: Double { lift.away ? 0.35 : 0.011 }

    /// One tab's place: its own in the row; the open one is held at the ends of the strip.
    private func slot(_ index: Int, tab: BrowserTab, tabs: [BrowserTab], carried: Int?, layout: BrowserTabStripLayout) -> some View {
        let open = tab.id == model.selectedTab, visible = model.visibleTabs, rtl = direction == .rightToLeft
        // A fine line between two tabs that have no plate of their own, as they lie now: while one is carried, also on both
        // sides of the place kept for it.
        func plate(_ place: Int) -> Bool { visible.contains(tabs[place].id) && (place != carried || lift.away) }
        let before = Self.neighbour(index, -1, carried: carried, slot: lift.slot, count: tabs.count), next = Self.neighbour(index, 1, carried: carried, slot: lift.slot, count: tabs.count)
        let parted = !plate(index) && before.map { !plate($0) } == true, after = !plate(index) && next.map { !plate($0) } == true
        return StripSlot(layout: layout, index: index, scrolled: open ? scrolled : nil) { small in
            BrowserTabChip(model, tab: tab, small: small, reveal: { show(layout) }) { lift.handle($0, model: model) }
        }
        .frame(width: layout.width(index), height: Self.height, alignment: .leading)
        .opacity(index == carried ? leftBehind : 1)
        .overlay(alignment: .leading) { line(parted) }
        // Lies on the first line of the next tab, and stands alone once this one lies over that.
        .overlay(alignment: .trailing) { line(after).offset(x: rtl ? -1 : 1) }
        .modifier(StripCover(layout: layout, index: index, scrolled: scrolled, rtl: rtl))
        .visualEffect { content, proxy in
            let box = proxy.frame(in: .scrollView(axis: .horizontal))
            let x = BrowserTabAxis.start(minX: box.minX, maxX: box.maxX, inMin: 0, inMax: layout.viewport, rtl: rtl)
            let place = layout.stacked(index, at: x)
            return content.offset(x: rtl ? x - place.x : place.x - x).opacity(place.seen ? 1 : 0)
        }
        .offset(x: shift(index, carried: carried, by: carried.map { rtl ? -layout.width($0) : layout.width($0) } ?? 0))
        .zIndex(open ? 1 : -Double(abs(index - middle)))
        .arrives(y: 10, scale: 0.8, anchor: .bottom)
    }

    private func line(_ shown: Bool) -> some View {
        Capsule().fill(Design.hairline).frame(width: 1, height: 18).opacity(shown ? 1 : 0).allowsHitTesting(false).motion(Design.Motion.quick, value: shown)
    }

    /// The tab beside this one, the carried one counted where it would go.
    static func neighbour(_ index: Int, _ step: Int, carried: Int?, slot: Int?, count: Int) -> Int? {
        let indices = 0..<count
        guard indices.contains(index), step == -1 || step == 1 else { return nil }
        // Only the carried tab and the interval it passes change places. Applying the same
        // operation in reverse maps the visual neighbour back to the original tab index.
        func moved(_ value: Int, from: Int, to: Int) -> Int {
            if value == from { return to }
            if from < value && value <= to { return value - 1 }
            if to <= value && value < from { return value + 1 }
            return value
        }
        guard let carried, let slot, indices.contains(carried), indices.contains(slot), carried != slot else {
            let next = index + step
            return indices.contains(next) ? next : nil
        }
        let next = moved(index, from: carried, to: slot) + step
        return indices.contains(next) ? moved(next, from: slot, to: carried) : nil
    }

    /// The other tabs make room where the carried one would go.
    private func shift(_ index: Int, carried: Int?, by step: CGFloat) -> CGFloat {
        guard let carried, let slot = lift.slot, index != carried else { return 0 }
        if carried < slot { return index > carried && index <= slot ? -step : 0 }
        return index >= slot && index < carried ? step : 0
    }
}

/// The glass under the tabs: one piece for the whole row, one for each pinned tab and for a tab that is held.
struct StripGround: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    var body: some View {
        // Little color, so that the page shines through, and a fine edge that shows where the glass is on a bar of any color.
        // Clear glass brightens what lies under it: on the pale bar of the light look it needs a shade of its own to be seen.
        let dark = scheme == .dark, strong = contrast == .increased, calm = Design.Topic.calm.color
        Color.clear.floatingGlass(.thin(dark ? calm.opacity(0.08) : Color.black.opacity(0.12)))
            .background { if !dark { Capsule().fill(calm.mix(with: .black, by: 0.3).opacity(strong ? 0.34 : 0.22)) } }
            .overlay { Capsule().strokeBorder(dark ? Color.white.opacity(strong ? 0.5 : 0.17) : Color.black.opacity(strong ? 0.55 : 0.2), lineWidth: strong ? 1.25 : 0.75) }
            .allowsHitTesting(false)
    }
}

/// Takes away what others hide of a tab in a stack. Its own modifier: scrolling redraws this alone, not the tab.
private struct StripCover: ViewModifier {
    let layout: BrowserTabStripLayout
    let index: Int
    let scrolled: StripOffset
    let rtl: Bool
    func body(content: Content) -> some View {
        let x = layout.start(index) - scrolled.x, cover = layout.covered(index, at: x), under = layout.beneath(index, at: x)
        content.mask {
            HStack(spacing: 0) {
                fade(rtl ? under.trailing : under.leading, from: .trailing)
                Rectangle()
                fade(rtl ? under.leading : under.trailing, from: .leading)
            }
            .padding(.leading, rtl ? outside(cover.trailing, under.trailing) : outside(cover.leading, under.leading))
            .padding(.trailing, rtl ? outside(cover.leading, under.leading) : outside(cover.trailing, under.trailing))
            .padding(.vertical, -20)
            .environment(\.layoutDirection, .leftToRight)
        }
    }
    /// Where nothing lies over the tab, lines and shadows may reach past its edge.
    private func outside(_ hidden: Double, _ under: Double) -> CGFloat { hidden > 0 || under > 0 ? hidden : -20 }
    /// What shows through the open tab: full at its edge, nothing any more where its title begins.
    private func fade(_ width: Double, from edge: UnitPoint) -> some View {
        LinearGradient(colors: [.black, .black.opacity(1 - width / BrowserTabStripLayout.lap)], startPoint: edge, endPoint: edge == .leading ? .trailing : .leading).frame(width: width)
    }
}

/// How far the strip is scrolled.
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
            .accessibilityAction(named: "Unpin Tab") { Design.Motion.run { model.setPinned(false, for: tab.id) } }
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
            if model.visibleTabs.contains(tab.id) { TabPlate(tint: nil, selected: selected).padding(-BrowserTabStrip.room).transition(.opacity) }
            else { StripGround().transition(.opacity) }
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
    @Environment(\.layoutDirection) private var direction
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
        .background { if visible { TabPlate(tint: tint, selected: selected).transition(.scale(scale: 0.8).combined(with: .opacity)) } }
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
                let left = (side == .left) == (direction == .leftToRight)
                Image(systemName: left ? "rectangle.lefthalf.filled" : "rectangle.righthalf.filled")
                    .font(.caption.weight(.medium)).foregroundStyle(Color.primary)
                    .accessibilityLabel(left ? "Left pane" : "Right pane")
            }
            // The page on screen shows its loading as a line under the bars; only a tab in the background needs a sign of its own.
            SiteIcon(icons: model.icons, address: tab.address, title: tab.title, size: 16).opacity(loading && !visible ? 0.35 : 1)
                .frame(width: 16, height: 16)
                .motion(Design.Motion.fade, value: loading)
            FadingTitle(text: tab.title).font(.subheadline.weight(selected ? .semibold : .regular)).foregroundStyle(Color.primary)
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
            report.frame.origin.x -= direction == .rightToLeft ? (sounding ? Self.soundWidth : 0) : close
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

/// The lighter bubble of the open tab (of both, side by side) on the strip's glass. At the ends of the strip the others pass
/// beneath it. A tab of a group carries its color.
private struct TabPlate: View {
    let tint: Color?
    let selected: Bool
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let light = Color.white.opacity(scheme == .dark ? (selected ? 0.12 : 0.07) : (selected ? 0.4 : 0.22))
        Color.clear.floatingGlass(.thin(tint.map { light.mix(with: $0, by: 0.3) } ?? light)).padding(BrowserTabStrip.room).allowsHitTesting(false)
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
