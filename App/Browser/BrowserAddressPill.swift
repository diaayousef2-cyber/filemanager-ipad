import Combine
import SwiftUI
import FileManagerCore

/// The address: site controls at its start, the host or the field, Reader and reload at its end. While the page loads
/// the pill itself fills up with light from its leading edge.
struct BrowserAddressPill: View {
    static let height: CGFloat = 46
    @ObservedObject var model: BrowserModel
    let tab: UUID
    let style: BrowserPageBar.Style
    let context: BrowserBarContext
    @State private var entry = ""
    @State private var finder = SuggestionFinder()

    private var focused: Bool { context.focusedAddress.wrappedValue == tab }
    private var address: String? { model.tab(tab)?.address }

    var body: some View {
        pill
            .onAppear { entry = Self.editable(address) }
            .onChange(of: address) { _, value in if !focused { entry = Self.editable(value) } }
            .onChange(of: focused) { _, now in
                if now { entry = model.pageURL(tab)?.absoluteString ?? ""; model.focus(tab); finder.prepare(in: model, tab: tab) } else { finder.discard() }
            }
            .onChange(of: entry) { _, text in suggest(text) }
            .onChange(of: model.selectedSession) { _, _ in finder.discard() }
            .onChange(of: model.preferences.suggestions) { _, enabled in
                finder.discard()
                if enabled && focused { suggest(entry) }
            }
            .onReceive(Publishers.Merge3(model.common.$bookmarks.dropFirst().map(\.count), model.common.$history.dropFirst().map(\.entries.count),
                                         model.$sessions.dropFirst().map(\.count))) { _ in
                guard focused, finder.prepared else { return }
                finder.discard()
                suggest(entry)
            }
            .onDisappear { finder.discard() }
    }

    private var pill: some View {
        HStack(spacing: 0) {
            Button { model.focus(tab); context.present(.site) } label: { ShieldButtonLabel(model: model, tab: tab) }
                .accessibilityIdentifier("browser.siteControls")
                .modifier(BrowserPanelPopover(context: context, panel: .site, tab: tab))
            ZStack {
                AddressEditor(text: $entry, focused: focused, placeholder: "Search or enter address",
                              focusChanged: { now in context.focusedAddress.wrappedValue = now ? tab : nil }, submit: submit)
                    .frame(height: Self.height)
                    .opacity(focused ? 1 : 0)
                    .allowsHitTesting(focused)
                    .accessibilityHidden(!focused)
                if !focused { BrowserHostLabel(model: model, tab: tab, style: style, context: context, edit: edit).transition(.opacity) }
            }
            .frame(minWidth: 40, minHeight: Self.height)
            .layoutPriority(1)
            if focused {
                if !entry.isEmpty { IconButton("Clear address", symbol: "xmark.circle.fill", tint: .secondary) { entry = "" }.arrives(scale: 0.6) }
            } else {
                PageButtons(model: model, tab: tab, reader: style != .split)
            }
        }
        .motion(Design.Motion.quick, value: entry.isEmpty)
        .background { plate }
        .anchorPreference(key: AddressSuggestionsKey.self, value: .bounds) { bounds in
            guard focused, !entry.isEmpty,
                  !finder.found.isEmpty || BrowserInput.resolve(entry, shortcuts: model.preferences.shortcuts) != nil else { return nil }
            return AddressSuggestions(bounds: bounds, content: AnyView(AddressSuggestionList(model: model, tab: tab, entry: entry, found: finder.found, submit: submit,
                                                                                             done: { context.focusedAddress.wrappedValue = nil })))
        }
    }

    private var plate: some View {
        let shape = RoundedRectangle.rounded(Self.height / 2), marked = model.visibleTabs.count > 1 && tab == model.selectedTab
        return ZStack {
            shape.fill(Design.panel)
            LoadingLight(page: model.page(tab), tint: Design.accent).clipShape(shape)
            shape.strokeBorder(focused ? Design.accent.opacity(0.75) : marked ? Design.accent.opacity(0.45) : Design.border, lineWidth: focused ? 1.5 : 0.75)
        }
        .elevation(focused ? .floating : .flat)
        .allowsHitTesting(false)
    }

    private static func editable(_ address: String?) -> String { address == "about:blank" ? "" : address ?? "" }
    private func suggest(_ text: String) { finder.look(for: focused ? text : "", in: model, tab: tab) }
    private func edit() { model.focus(tab); context.focusedAddress.wrappedValue = tab }
    private func submit() {
        let text = entry
        context.focusedAddress.wrappedValue = nil
        model.navigate(text, in: tab)
    }
}

/// Reader, when the page is an article, and Reload, which turns into Stop while the page loads.
private struct PageButtons: View {
    @ObservedObject var model: BrowserModel
    let tab: UUID
    let reader: Bool
    var body: some View {
        let page = model.page(tab), reading = page.article != nil
        HStack(spacing: 0) {
            if reader, page.readerAvailable || reading {
                IconButton(reading ? "Close Reader" : "Show Reader", symbol: reading ? "doc.plaintext.fill" : "doc.plaintext", tint: reading ? Design.accent : nil) { model.toggleReader(tab) }
                    .accessibilityIdentifier("browser.reader")
                    .arrives(scale: 0.6)
            }
            IconButton(page.loading ? "Stop loading" : "Reload page", symbol: page.loading ? "xmark" : "arrow.clockwise") {
                if page.loading { model.views[tab]?.stopLoading() } else { model.reload(tab) }
            }
            .accessibilityIdentifier("browser.reload")
            .contextMenu {
                Button("Reload from the Website", systemImage: "arrow.clockwise.icloud") { model.reloadFromOrigin(tab) }
                BrowserModeButton(model: model, tab: tab)
            }
            .disabled(!page.loading && model.pageURL(tab) == nil)
        }
        .motion(Design.Motion.quick, value: page.readerAvailable || reading)
    }
}

/// The host when not editing: tap to edit, swipe sideways to change tab, swipe up for the tab overview, hold for
/// Paste and Go. A lock stands for a secure connection, a chip in words for one that is not.
private struct BrowserHostLabel: View {
    @ObservedObject var model: BrowserModel
    let tab: UUID
    let style: BrowserPageBar.Style
    let context: BrowserBarContext
    let edit: () -> Void
    private enum SwipeDirection { case sideways, up }
    @State private var swipe: SwipeDirection?

    var body: some View {
        let url = model.pageURL(tab)
        label(url)
            .frame(maxWidth: .infinity, minHeight: BrowserAddressPill.height)
            .contentShape(Rectangle())
            .onTapGesture(perform: edit)
            .modifier(BrowserAddressDrag(model: model, tab: tab, hold: context.hold, edit: edit))
            .gesture(DragGesture(minimumDistance: 14, coordinateSpace: .global).onChanged { value in
                let dx = value.translation.width, dy = value.translation.height
                if swipe == nil { swipe = abs(dx) > abs(dy) * 1.2 ? .sideways : .up }
                if swipe == .sideways { context.swipeTabs(tab, .moved(dx)) }
            }.onEnded { value in
                let direction = swipe
                swipe = nil
                if direction == .sideways { context.swipeTabs(tab, .ended(value.translation.width, velocity: value.velocity.width)) }
                else if value.translation.height < -40 || value.velocity.height < -500 { context.showOverview() }
            })
            .hoverEffect(.highlight)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(url.map { "Address, " + BrowserModel.host($0) + ($0.scheme == "https" ? ", secure connection" : ", not secure") } ?? "Address")
            .accessibilityHint("Edits the address. Swipe left or right to change tabs.")
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("browser.addressLabel")
            .accessibilityValue(style == .split ? (model.split?.leading == tab ? "Left pane" : "Right pane") : "")
            .accessibilityAction { edit() }
            .accessibilityAction(named: "Next Tab") { if let next = model.adjacentTab(tab, forward: true) { model.selectTab(next) } }
            .accessibilityAction(named: "Previous Tab") { if let next = model.adjacentTab(tab, forward: false) { model.selectTab(next) } }
    }

    private func label(_ url: URL?) -> some View {
        HStack(spacing: 6) {
            if let url {
                if url.scheme == "https" { Image(systemName: "lock.fill").font(.caption2).foregroundStyle(.secondary) }
                else {
                    ViewThatFits(in: .horizontal) {
                        FactChip("Not Secure", symbol: "exclamationmark.triangle.fill", tint: Design.warning)
                        Image(systemName: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(Design.warning)
                    }
                }
                Text(BrowserModel.host(url)).font(.body.weight(.medium)).lineLimit(1).truncationMode(.head).layoutPriority(1)
            } else {
                Text(model.incognito ? "Search privately or enter address" : "Search or enter address").foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .id(url?.host)
        .transition(.opacity)
        .motion(Design.Motion.fade, value: url?.host)
    }
}

/// Light that fills the address as its page arrives, with a bright edge along the bottom; it runs to the end and fades
/// when the page is there. The only view that follows the progress.
private struct LoadingLight: View {
    let page: BrowserPageState
    let tint: Color
    @State private var value = 0.0
    @State private var shown = false
    @State private var ending: Task<Void, Never>?

    var body: some View {
        GeometryReader { bounds in
            let width = max(0, min(1, value)) * bounds.size.width
            ZStack(alignment: .bottomLeading) {
                LinearGradient(colors: [tint.opacity(0.04), tint.opacity(0.24)], startPoint: .leading, endPoint: .trailing).frame(width: width)
                LinearGradient(colors: [tint.opacity(0.5), tint], startPoint: .leading, endPoint: .trailing).frame(width: width, height: 2.5)
            }
            .frame(maxHeight: .infinity, alignment: .bottomLeading)
        }
        .opacity(shown ? 1 : 0)
        .accessibilityHidden(true)
        .onChange(of: page.loading, initial: true) { _, now in
            ending?.cancel()
            if now {
                value = max(0.06, min(0.95, page.progress))
                Design.Motion.run(Design.Motion.fade) { shown = true }
            } else if shown {
                Design.Motion.run(Design.Motion.fade) { value = 1 }
                ending = Task {
                    do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                    Design.Motion.run(Design.Motion.fade) { shown = false }
                }
            }
        }
        .onChange(of: page.progress) { _, now in
            // Small steps are left out: each one is a whole animation.
            if page.loading, now > value + 0.03 || now >= 0.98 { Design.Motion.run(Design.Motion.progress) { value = min(0.98, now) } }
        }
    }
}

/// Holding the address: beside another page it picks the pane up; alone it offers Paste and Go.
private struct BrowserAddressDrag: ViewModifier {
    @ObservedObject var model: BrowserModel
    let tab: UUID
    let hold: (TabHold) -> Bool
    let edit: () -> Void

    func body(content: Content) -> some View {
        if model.visibleTabs.count > 1 {
            content.overlay {
                TabTouch(item: BrowserTabDrag(owner: model.tabDragToken, session: model.selectedSession, tab: tab, fromAddress: true), select: edit, hold: hold)
                    .accessibilityHidden(true)
            }
        } else {
            content.contextMenu {
                // Even the menu's availability must not consult another app’s
                // clipboard while this view is built. Read only after an explicit tap.
                Button("Paste and Go", systemImage: "doc.on.clipboard", action: paste)
                if let url = model.pageURL(tab) {
                    Button("Copy Address", systemImage: "link") { UIPasteboard.general.url = url }
                    Button("Copy Title", systemImage: "textformat") { UIPasteboard.general.string = model.tab(tab)?.title }
                }
            }
        }
    }
    private func paste() {
        let board = UIPasteboard.general
        guard let text = (board.url?.absoluteString ?? board.string)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, text.utf8.count <= 2048 else {
            model.showBanner(tab, BrowserBanner(title: "No address or search text to paste.", symbol: "clipboard"))
            return
        }
        model.navigate(text, in: tab)
    }
}
