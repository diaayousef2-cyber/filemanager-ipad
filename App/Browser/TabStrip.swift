import SwiftUI
import UIKit
import FileManagerCore

/// The tabs, all of one width, between the window's corners. The strip always gives a little under the finger; tabs that
/// do not fit wait in a pile at either end. The + at its end is `BrowserNewTabCorner`, which lies over the room kept here.
struct BrowserTabStrip: View {
    static let inset: CGFloat = 3, height: CGFloat = 44
    @ObservedObject var model: BrowserModel
    @ObservedObject var lift: TabLift
    let style: BrowserPageBar.Style
    let context: BrowserBarContext
    @State private var position = ScrollPosition(edge: .leading)
    @State private var middle = 0

    var body: some View {
        CornerBar(spacing: Design.Space.xs) {
            GeometryReader { space in
                strip(BrowserTabStripLayout(count: model.tabs.count, selected: model.tabs.firstIndex { $0.id == model.selectedTab }, viewport: space.size.width))
            }
            .frame(height: Self.height + Self.inset * 2)
            if style == .compact || style == .split { BrowserSessionMenu(model: model, compact: true, present: context.present) }
            if style == .split, let center = model.downloads {
                DownloadsButton(center: center) { context.present(.downloads) }.modifier(BrowserPanelPopover(context: context, panel: .downloads, tab: model.selectedTab))
            }
            BrowserNewTabRoom()
        }
        .buttonStyle(.press)
    }

    private func strip(_ layout: BrowserTabStripLayout) -> some View {
        let carried = carriedTab
        return ScrollView(.horizontal) {
            HStack(spacing: BrowserTabStripLayout.gap) {
                ForEach(Array(model.tabs.enumerated()), id: \.element.id) { index, tab in slot(index, tab: tab, carried: carried, layout: layout) }
            }
            .motion(value: model.tabs.map(\.id))
            .padding(.vertical, Self.inset)
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.always, axes: .horizontal)
        .scrollPosition($position)
        .accessibilityIdentifier("browser.tabStrip")
        .onScrollGeometryChange(for: Double.self) { $0.contentOffset.x } action: { _, offset in
            lift.ruler.offset = offset
            let now = layout.middle(offset: offset)
            if now != middle { middle = now }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { lift.ruler.frame = $0 }
        .onChange(of: layout, initial: true) { _, now in
            lift.ruler.layout = now
            middle = now.middle(offset: lift.ruler.offset)
        }
        .onAppear {
            lift.ruler.scroll = { position.scrollTo(x: $0) }
            if let selected = layout.selected { position.scrollTo(x: layout.centering(selected)) }
        }
        .onDisappear { lift.ruler.stopDrift(); lift.ruler.scroll = { _ in } }
        .onChange(of: model.selectedTab) { _, _ in
            if let selected = layout.selected { Design.Motion.run { position.scrollTo(x: layout.centering(selected)) } }
        }
    }

    private var carriedTab: Int? {
        guard let held = lift.held, !held.item.fromAddress else { return nil }
        return model.tabs.firstIndex { $0.id == held.item.tab }
    }

    /// One tab's place: its own in the row, unless that lies past an end and it waits in the pile there.
    private func slot(_ index: Int, tab: BrowserTab, carried: Int?, layout: BrowserTabStripLayout) -> some View {
        let depth: Double = tab.id == model.selectedTab ? 1_000 : Double(-abs(index - middle))
        return BrowserTabChip(model, tab: tab) { lift.handle($0, model: model) }
            .frame(width: layout.width, height: Self.height)
            .opacity(index == carried ? 0 : 1)
            .visualEffect { content, proxy in
                let x: CGFloat = proxy.frame(in: .scrollView(axis: .horizontal)).minX
                let place: CGFloat = layout.place(index, at: x)
                return content.offset(x: place - x)
            }
            .offset(x: shift(index, carried: carried, layout: layout))
            .zIndex(depth)
            .arrives(y: 10, scale: 0.8, anchor: .bottom)
    }

    /// The other tabs make room where the carried one would go.
    private func shift(_ index: Int, carried: Int?, layout: BrowserTabStripLayout) -> CGFloat {
        guard let carried, let slot = lift.slot, index != carried else { return 0 }
        if carried < slot { return index > carried && index <= slot ? -layout.step : 0 }
        return index >= slot && index < carried ? layout.step : 0
    }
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
    @State private var hovering = false

    init(_ model: BrowserModel, tab: BrowserTab, hold: @escaping (TabHold) -> Bool = { _ in false }) {
        self.model = model; self.tab = tab; self.hold = hold
        selected = tab.id == model.selectedTab
        visible = model.visibleTabs.contains(tab.id)
        side = visible ? model.split.map { $0.leading == tab.id ? .left : .right } : nil
        tint = model.group(tab.group)?.tint.color
    }

    var body: some View {
        let page = model.page(tab.id), sounding = page.audible || page.muted
        HStack(spacing: 0) {
            Button(action: choose) { face(loading: page.loading, tight: visible || hovering || sounding) }
                .accessibilityLabel(tab.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("browser.tab")
                .accessibilityAction(named: "Close") { model.closeTab(tab.id) }
                .overlay { touch(sounding: sounding).accessibilityHidden(true) }
            if sounding { soundButton(muted: page.muted).arrives(scale: 0.5) }
            if visible || hovering { closeButton.arrives(scale: 0.5) }
        }
        .buttonStyle(.press)
        .background { TabPlate(tint: tint, selected: selected, visible: visible) }
        .overlay(alignment: .bottom) {
            if let tint { Capsule().fill(tint).frame(height: 3).padding(.horizontal, Design.Space.l).allowsHitTesting(false).transition(.opacity) }
        }
        .clipShape(.rounded(Design.Radius.control))
        .motion(Design.Motion.quick, value: tint)
        .motion(Design.Motion.quick, value: selected)
        .motion(Design.Motion.quick, value: visible)
        .motion(Design.Motion.quick, value: hovering)
        .motion(Design.Motion.quick, value: sounding)
        .onHover { hovering = $0 }
    }

    private func face(loading: Bool, tight: Bool) -> some View {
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
            Text(tab.title).font(.subheadline.weight(selected ? .semibold : .regular)).foregroundStyle(visible ? Color.primary : Color.secondary)
                .lineLimit(1).contentTransition(.opacity)
        }
        .padding(.leading, Design.Space.m).padding(.trailing, tight ? 0 : Design.Space.m)
        .frame(maxWidth: .infinity, minHeight: BrowserTabStrip.height, alignment: .leading)
        .contentShape(Rectangle())
        .motion(Design.Motion.fade, value: tab.title)
    }

    private func touch(sounding: Bool) -> some View {
        TabTouch(item: BrowserTabDrag(owner: model.tabDragToken, session: model.selectedSession, tab: tab.id), select: choose) { report in
            // The whole tab is picked up, not only the part with the title.
            var report = report
            report.frame.size.width += (sounding ? Self.soundWidth : 0) + (visible || hovering ? Self.closeWidth : 0)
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
    private func choose() { if selected { model.scrollToTop(tab.id) } else { model.selectTab(tab.id) } }
}

/// A tab's surface. Opaque: in a pile one tab lies on another. A tab of a group carries its color, stronger while it is open.
private struct TabPlate: View {
    let tint: Color?
    let selected: Bool
    let visible: Bool
    var body: some View {
        let shape = RoundedRectangle.rounded(Design.Radius.control), wash = tint ?? .clear
        ZStack {
            shape.fill(Design.canvas)
            shape.fill(Design.fill).opacity(visible ? 0 : 1)
            shape.fill(Design.panel).opacity(visible ? 1 : 0)
            shape.fill(LinearGradient(colors: [wash.opacity(visible ? 0.22 : 0.12), wash.opacity(0.03)], startPoint: .top, endPoint: .bottom))
            shape.strokeBorder(selected ? (tint ?? Color.primary).opacity(tint == nil ? 0.32 : 0.55) : Design.border, lineWidth: selected ? 1.25 : 0.75)
        }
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
