import SwiftUI
import UIKit
import FileManagerCore

/// A tap does one thing, holding another: no list in between.
struct HoldButton<Content: View>: View {
    let label: String
    let hint: String
    var tap: () -> Void
    var hold: () -> Void
    @ViewBuilder var content: Content
    @State private var pressed = false

    var body: some View {
        content
            .scaleEffect(pressed ? 0.9 : 1).opacity(pressed ? 0.65 : 1)
            .motion(Design.Motion.quick, value: pressed)
            .contentShape(Rectangle())
            .onTapGesture(perform: tap)
            .onLongPressGesture(minimumDuration: 0.32) {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                pressed = false
                hold()
            } onPressingChanged: { pressed = $0 }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label).accessibilityHint(hint).accessibilityAddTraits(.isButton)
            .accessibilityAction { tap() }
            .accessibilityAction(named: Text(hint)) { hold() }
    }
}

/// The tabs, all of one width. The strip always gives a little under the finger; tabs that do not fit
/// wait in a pile at either end.
struct BrowserTabStrip: View {
    static let inset: CGFloat = 3, height: CGFloat = 44
    @ObservedObject var model: BrowserModel
    @ObservedObject var lift: TabLift
    let style: BrowserPageBar.Style
    let context: BrowserBarContext
    var showFiles: (() -> Void)?
    var lock: (() -> Void)?
    @State private var position = ScrollPosition(edge: .leading)
    @State private var middle = 0

    var body: some View {
        HStack(spacing: 4) {
            if let showFiles {
                Button(action: showFiles) { BrowserIcon(symbol: model.privateLibrary ? "lock.shield" : "folder") }
                    .accessibilityLabel("Files").accessibilityIdentifier("browser.files")
            }
            GeometryReader { space in
                strip(BrowserTabStripLayout(count: model.tabs.count, selected: model.tabs.firstIndex { $0.id == model.selectedTab }, viewport: space.size.width))
            }
            .frame(height: Self.height + Self.inset * 2)
            if style != .wide { BrowserSessionMenu(model: model, compact: true, present: context.present) }
            if style == .split, let center = model.downloads {
                DownloadsButton(center: center) { context.present(.downloads) }.modifier(BrowserPanelPopover(context: context, panel: .downloads, tab: model.selectedTab))
            }
            HoldButton(label: "New tab", hint: "Show all tabs", tap: { model.newTab() }, hold: context.showOverview) { BrowserIcon(symbol: "plus", accented: true) }
                .accessibilityValue("\(model.tabs.count) open").accessibilityIdentifier("browser.newTab")
            if let lock {
                Button(action: lock) { BrowserIcon(symbol: "lock.fill") }
                    .accessibilityLabel("Lock library").accessibilityIdentifier("browser.lock")
            }
        }
        .buttonStyle(.press)
        .padding(.horizontal, 6)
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
        return BrowserTabChip(model: model, tab: tab) { lift.handle($0, model: model) }
            .frame(width: layout.width, height: Self.height)
            .opacity(index == carried ? 0 : 1)
            .visualEffect { content, proxy in
                let x: CGFloat = proxy.frame(in: .scrollView(axis: .horizontal)).minX
                let place: CGFloat = layout.place(index, at: x)
                return content.offset(x: place - x)
            }
            .offset(x: shift(index, carried: carried, layout: layout))
            .zIndex(depth)
            .arrives(scale: 0.8)
    }

    /// The other tabs make room where the carried one would go.
    private func shift(_ index: Int, carried: Int?, layout: BrowserTabStripLayout) -> CGFloat {
        guard let carried, let slot = lift.slot, index != carried else { return 0 }
        if carried < slot { return index > carried && index <= slot ? -layout.step : 0 }
        return index >= slot && index < carried ? layout.step : 0
    }
}

struct BrowserTabChip: View {
    @ObservedObject var model: BrowserModel
    let tab: BrowserTab
    var hold: (TabHold) -> Bool = { _ in false }
    @State private var hovering = false

    private var selected: Bool { tab.id == model.selectedTab }
    private var visible: Bool { model.visibleTabs.contains(tab.id) }
    private var sounding: Bool { model.audibleTabs.contains(tab.id) || model.mutedTabs.contains(tab.id) }

    var body: some View {
        let tint = model.group(tab.group)?.tint.color
        HStack(spacing: 0) {
            Button(action: choose) { face }
                .accessibilityLabel(tab.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("browser.tab")
                .accessibilityAction(named: "Close") { model.closeTab(tab.id) }
                .overlay { touch.accessibilityHidden(true) }
            if sounding { soundButton.arrives(scale: 0.5) }
            if visible || hovering { closeButton.arrives(scale: 0.5) }
        }
        .buttonStyle(.press)
        .background {
            let shape = RoundedRectangle(cornerRadius: 12)
            // Opaque: in a pile one tab lies on another.
            ZStack {
                shape.fill(Design.canvas)
                shape.fill(Color(uiColor: .tertiarySystemFill)).opacity(visible ? 0 : 1)
                shape.fill(Design.panel).opacity(visible ? 1 : 0)
                shape.strokeBorder(selected ? Design.accent.opacity(0.4) : Color.primary.opacity(0.1), lineWidth: 1)
            }
        }
        .overlay(alignment: .bottom) {
            if let tint { Capsule().fill(tint).frame(height: 3).padding(.horizontal, 12).allowsHitTesting(false).transition(.opacity) }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .motion(Design.Motion.quick, value: tint)
        .motion(Design.Motion.quick, value: selected)
        .motion(Design.Motion.quick, value: visible)
        .motion(Design.Motion.quick, value: hovering)
        .motion(Design.Motion.quick, value: sounding)
        .onHover { hovering = $0 }
    }

    private var face: some View {
        let loading = model.loadingTabs.contains(tab.id)
        return HStack(spacing: 7) {
            if let split = model.split, visible {
                Image(systemName: split.leading == tab.id ? "rectangle.lefthalf.filled" : "rectangle.righthalf.filled")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(selected ? Design.accent : Color.secondary)
                    .accessibilityLabel(split.leading == tab.id ? "Left pane" : "Right pane")
            }
            ZStack {
                if loading { ProgressView().controlSize(.mini).tint(Design.accent).transition(.opacity) }
                else { SiteIcon(icons: model.icons, address: tab.address, title: tab.title, size: 16).transition(.opacity) }
            }
            .frame(width: 16, height: 16)
            .motion(Design.Motion.fade, value: loading)
            Text(tab.title).font(selected ? .subheadline.weight(.semibold) : .subheadline).lineLimit(1)
        }
        .padding(.leading, 12).padding(.trailing, visible || hovering || sounding ? 2 : 12)
        .frame(maxWidth: .infinity, minHeight: BrowserTabStrip.height, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var touch: some View {
        TabTouch(item: BrowserTabDrag(owner: model.tabDragToken, session: model.selectedSession, tab: tab.id), select: choose) { report in
            // The whole tab is picked up, not only the part with the title.
            var report = report
            report.frame.size.width += (sounding ? Self.soundWidth : 0) + (visible || hovering ? Self.closeWidth : 0)
            return hold(report)
        }
    }

    private static let soundWidth: CGFloat = 30, closeWidth: CGFloat = 34

    private var soundButton: some View {
        let muted = model.mutedTabs.contains(tab.id)
        return Button { model.toggleMute(tab.id) } label: {
            Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill").font(.system(size: 11, weight: .semibold))
                .contentTransition(.symbolEffect(.replace)).foregroundStyle(muted ? Color.secondary : Design.accent)
                .frame(width: Self.soundWidth, height: BrowserTabStrip.height).contentShape(Rectangle())
        }
        .accessibilityLabel(muted ? "Unmute \(tab.title)" : "Mute \(tab.title)").accessibilityIdentifier("browser.tab.sound")
    }

    private var closeButton: some View {
        Button { model.closeTab(tab.id) } label: {
            Image(systemName: "xmark").font(.system(size: 11, weight: .bold)).foregroundStyle(.secondary)
                .frame(width: Self.closeWidth, height: BrowserTabStrip.height).contentShape(Rectangle())
        }
        .accessibilityLabel("Close \(tab.title)").accessibilityIdentifier("browser.tab.close")
    }

    /// A tap on the open tab takes its page back to the top.
    private func choose() { if selected { model.scrollToTop(tab.id) } else { model.selectTab(tab.id) } }
}
