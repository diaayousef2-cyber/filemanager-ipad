import Combine
import SwiftUI
import WebKit
import FileManagerCore

struct BrowserIcon: View {
    let symbol: String
    var count = 0
    var accented = false

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 19, weight: .medium))
            .contentTransition(.symbolEffect(.replace))
            .foregroundStyle(accented ? Design.accent : Color.primary)
            .frame(minWidth: 46, minHeight: 46)
            .contentShape(Rectangle())
            .overlay(alignment: .topTrailing) {
                if count > 0 {
                    Text(count > 99 ? "99+" : count.formatted())
                        .font(.system(size: 10, weight: .bold, design: .rounded)).monospacedDigit()
                        .contentTransition(.numericText(value: Double(count)))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(Design.accent, in: Capsule())
                        .offset(x: 1, y: 1).accessibilityHidden(true).allowsHitTesting(false)
                        .arrives(scale: 0.4)
                }
            }
            .motion(Design.Motion.quick, value: count)
            .motion(Design.Motion.quick, value: symbol)
            .hoverEffect(.highlight)
    }
}

struct BrowserPanelHeader<Controls: View>: View {
    let title: String
    @ViewBuilder var controls: Controls

    var body: some View {
        HStack(spacing: 4) {
            Text(title).font(.headline).lineLimit(1).padding(.leading, 6)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            controls
        }
        .buttonStyle(.press)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
    }
}

/// The session menu (profiles, Incognito).
struct BrowserSessionMenu: View {
    @ObservedObject var model: BrowserModel
    var compact: Bool
    var present: (BrowserPanel) -> Void

    var body: some View {
        Menu {
            ForEach(model.sessions) { session in
                Button {
                    model.switchSession(session.id)
                } label: {
                    Label(session.name, systemImage: session.id == model.selectedSession ? "checkmark" : (session.incognito == true ? "eye.slash" : "person.crop.circle"))
                }
            }
            Divider()
            if !model.sessions.contains(where: { $0.incognito == true }) {
                Button("Open Incognito", systemImage: "eye.slash", action: model.enterIncognito)
            }
            Button("Manage Sessions", systemImage: "person.2") { present(.sessions) }
        } label: {
            let symbol = model.incognito ? "eye.slash.fill" : model.privateLibrary ? "lock.shield.fill" : "person.crop.circle.fill"
            if compact { BrowserIcon(symbol: symbol, accented: true) }
            else {
                Label(model.sessions[model.sessionIndex].name, systemImage: symbol)
                    .font(.subheadline.weight(.semibold)).lineLimit(1)
                    .frame(maxWidth: 150, minHeight: 46).padding(.horizontal, 8)
                    .contentShape(Rectangle())
                    .hoverEffect(.highlight)
            }
        }
        .accessibilityLabel("Sessions")
        .accessibilityValue(model.sessions[model.sessionIndex].name)
        .accessibilityIdentifier("browser.sessions")
    }
}

/// Everything a pane's address bar needs from the browser view.
struct BrowserBarContext {
    var focusedAddress: FocusState<UUID?>.Binding
    /// The panel that shows, and the tab whose button it comes from.
    var panel: BrowserPanelRequest?
    var present: (BrowserPanel) -> Void
    var dismissPanel: () -> Void
    var content: (BrowserPanel) -> AnyView
    var showOverview: () -> Void
    var hold: (TabHold) -> Bool
    var swipeTabs: (UUID, TabSwipePhase) -> Void
}

/// A panel that opens out of its own button, like the site controls.
struct BrowserPanelPopover: ViewModifier {
    let context: BrowserBarContext
    let panel: BrowserPanel
    let tab: UUID

    func body(content: Content) -> some View {
        content.popover(isPresented: Binding(get: { context.panel == BrowserPanelRequest(panel: panel, tab: tab) }, set: { if !$0 { context.dismissPanel() } }), arrowEdge: .top) {
            context.content(panel).frame(minWidth: 380, idealWidth: 440, minHeight: 480, idealHeight: 640)
        }
    }
}

/// One pane's bar: back, forward when there is something ahead, the address pill (site controls, host or
/// field, Reader, reload), downloads, detected media and the page menu. Beside another pane, and in a
/// narrow window, the strip above holds the sessions (and, beside another pane, the downloads).
struct BrowserPageBar: View {
    enum Style { case wide, compact, split }
    @ObservedObject var model: BrowserModel
    let tab: UUID
    @ObservedObject var view: WebPageState
    let style: Style
    let context: BrowserBarContext
    @State private var entry = ""
    @State private var selection: TextSelection?
    @State private var suggestions: [BrowserSuggestion] = []
    @State private var lookup: Task<Void, Never>?
    private enum SwipeDirection { case sideways, up }
    @State private var swipe: SwipeDirection?

    private var focused: Bool { context.focusedAddress.wrappedValue == tab }
    private var entryTab: BrowserTab? { model.tab(tab) }

    var body: some View {
        HStack(spacing: 2) {
            historyButton(backward: true)
            ForwardSlot(shown: model.canGoForward(tab)) { historyButton(backward: false) }
            if style == .wide { BrowserSessionMenu(model: model, compact: false, present: context.present) }
            addressPill.layoutPriority(1)
            if style != .split, let center = model.downloads {
                DownloadsButton(center: center) { context.present(.downloads) }.modifier(BrowserPanelPopover(context: context, panel: .downloads, tab: tab))
            }
            mediaButton
            BrowserPageMenu(model: model, tab: tab, view: view, compact: style == .compact, context: context)
        }
        .buttonStyle(.press)
        .padding(.horizontal, style == .compact ? 8 : 10).padding(.vertical, 4)
        .overlay(alignment: .bottomLeading) { LoadingLine(loading: view.loading, progress: view.progress) }
        .motion(value: model.canGoForward(tab))
        .motion(Design.Motion.quick, value: focused)
        .zIndex(focused ? 2 : 0)
        .onAppear { entry = entryTab?.address == "about:blank" ? "" : (entryTab?.address ?? "") }
        .onChange(of: entryTab?.address) { _, value in if !focused { entry = value == "about:blank" ? "" : (value ?? "") } }
        .onChange(of: focused) { _, now in
            if now {
                entry = model.pageURL(tab)?.absoluteString ?? ""
                selection = TextSelection(range: entry.startIndex..<entry.endIndex)
                model.focus(tab)
            } else { suggestions = []; lookup?.cancel() }
        }
        .onChange(of: entry) { _, text in suggest(text) }
    }

    // MARK: Address pill

    private var addressPill: some View {
        HStack(spacing: 0) {
            Button { model.focus(tab); context.present(.site) } label: { ShieldButtonLabel(model: model, tab: tab) }
                .accessibilityIdentifier("browser.siteControls")
                .modifier(BrowserPanelPopover(context: context, panel: .site, tab: tab))
            ZStack {
                TextField("Search or enter address", text: $entry, selection: $selection)
                    .keyboardType(.webSearch).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .submitLabel(.go).focused(context.focusedAddress, equals: tab)
                    .accessibilityIdentifier("browser.address")
                    .onSubmit(submit)
                    .opacity(focused ? 1 : 0)
                    .allowsHitTesting(focused)
                    .accessibilityHidden(!focused)
                if !focused { hostLabel }
            }
            .frame(minWidth: 40, minHeight: 46)
            .layoutPriority(1)
            if focused {
                if !entry.isEmpty {
                    Button { entry = "" } label: { BrowserIcon(symbol: "xmark.circle.fill") }.accessibilityLabel("Clear address").arrives(scale: 0.6)
                }
            } else {
                if style != .split, model.readerAvailable.contains(tab) || model.readerArticles[tab] != nil {
                    Button { model.toggleReader(tab) } label: {
                        BrowserIcon(symbol: model.readerArticles[tab] != nil ? "doc.plaintext.fill" : "doc.plaintext", accented: model.readerArticles[tab] != nil)
                    }
                    .accessibilityLabel(model.readerArticles[tab] != nil ? "Close Reader" : "Show Reader")
                    .accessibilityIdentifier("browser.reader")
                    .arrives(scale: 0.6)
                }
                Button {
                    if view.loading { view.view?.stopLoading() } else { model.reload(tab) }
                } label: { BrowserIcon(symbol: view.loading ? "xmark" : "arrow.clockwise") }
                    .accessibilityLabel(view.loading ? "Stop loading" : "Reload page")
                    .accessibilityIdentifier("browser.reload")
                    .contextMenu {
                        Button("Reload from the Website", systemImage: "arrow.clockwise.icloud") { model.reloadFromOrigin(tab) }
                        BrowserModeButton(model: model, tab: tab)
                    }
                    .disabled(!view.loading && model.pageURL(tab) == nil)
            }
        }
        .motion(Design.Motion.quick, value: entry.isEmpty)
        .motion(Design.Motion.quick, value: model.readerAvailable.contains(tab))
        .background(Design.panel, in: RoundedRectangle(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14).strokeBorder(Design.accent.opacity(focused ? 0.65 : model.visibleTabs.count > 1 && tab == model.selectedTab ? 0.35 : 0.08))
                .allowsHitTesting(false)
        }
        .anchorPreference(key: AddressSuggestionsKey.self, value: .bounds) { bounds in
            guard focused, !entry.isEmpty,
                  !suggestions.isEmpty || BrowserInput.resolve(entry, shortcuts: model.preferences.shortcuts) != nil else { return nil }
            return AddressSuggestions(bounds: bounds, content: AnyView(suggestionList))
        }
    }

    /// The host (with a lock) when not editing: tap to edit, swipe sideways to change tab, swipe up for
    /// the tab overview, hold for Paste and Go.
    private var hostLabel: some View {
        let url = model.pageURL(tab)
        let secure = url?.scheme == "https"
        return HStack(spacing: 5) {
            if let url {
                Image(systemName: secure ? "lock.fill" : "exclamationmark.triangle.fill")
                    .font(.caption2).foregroundStyle(secure ? Color.secondary : Color.orange)
                    .accessibilityLabel(secure ? "Secure connection" : "Not secure")
                Text(Self.displayHost(url)).font(.body.weight(.medium)).lineLimit(1).truncationMode(.head)
            } else {
                Text(model.incognito ? "Search privately or enter address" : "Search or enter address").foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 46)
        .contentShape(Rectangle())
        .onTapGesture(perform: editAddress)
        .modifier(BrowserAddressDrag(model: model, tab: tab, hold: context.hold, edit: editAddress))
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
        .accessibilityElement(children: .combine)
        .accessibilityLabel(url.map { "Address, " + Self.displayHost($0) } ?? "Address")
        .accessibilityHint("Edits the address. Swipe left or right to change tabs.")
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("browser.addressLabel")
        .accessibilityValue(style == .split ? (model.split?.leading == tab ? "Left pane" : "Right pane") : "")
        .accessibilityAction { editAddress() }
        .accessibilityAction(named: "Next Tab") { if let next = model.adjacentTab(tab, forward: true) { model.selectTab(next) } }
        .accessibilityAction(named: "Previous Tab") { if let next = model.adjacentTab(tab, forward: false) { model.selectTab(next) } }
    }

    private func editAddress() {
        model.focus(tab)
        context.focusedAddress.wrappedValue = tab
    }

    static func displayHost(_ url: URL) -> String {
        let host = url.host ?? url.absoluteString
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    private func submit() {
        let text = entry
        context.focusedAddress.wrappedValue = nil
        model.navigate(text, in: tab)
    }

    // MARK: Suggestions

    private func suggest(_ text: String) {
        lookup?.cancel()
        guard focused, model.preferences.suggestions, !text.isEmpty, text != model.pageURL(tab)?.absoluteString else { suggestions = []; return }
        let tabs = model.tabs.filter { $0.id != tab }.map { (id: $0.id, title: $0.title, address: $0.address) }
        let bookmarks = model.incognito ? [] : model.bookmarks.items
        let history = model.incognito ? [] : model.sessionEntries
        lookup = Task {
            try? await Task.sleep(for: .milliseconds(70))
            guard !Task.isCancelled else { return }
            let result = await Task.detached(priority: .userInitiated) {
                BrowserSuggestion.rank(text, tabs: tabs, bookmarks: bookmarks, history: history, limit: 7)
            }.value
            guard !Task.isCancelled else { return }
            suggestions = result
        }
    }

    private var suggestionList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if let resolution = BrowserInput.resolve(entry, shortcuts: model.preferences.shortcuts) {
                    Button(action: submit) { row(symbol: symbol(resolution), title: title(resolution), detail: nil, icon: nil) }
                        .accessibilityIdentifier("browser.suggestion.go")
                }
                ForEach(suggestions) { item in
                    Button {
                        context.focusedAddress.wrappedValue = nil
                        if case .tab(let id) = item.source { model.selectTab(id) }
                        else { model.navigate(item.address, in: tab) }
                    } label: {
                        row(symbol: nil, title: item.title, detail: (Self.sourceLabel(item.source).map { $0 + " · " } ?? "") + (URL(string: item.address).map(Self.displayHost) ?? item.address), icon: item.address)
                    }
                    .accessibilityIdentifier("browser.suggestion")
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .buttonStyle(.pressCard)
        .frame(height: CGFloat(min(6, suggestions.count + 1)) * 48 + 8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(.quaternary) }
        .shadow(color: .black.opacity(0.16), radius: 12, y: 5)
    }

    private func row(symbol: String?, title: String, detail: String?, icon: String?) -> some View {
        HStack(spacing: 12) {
            if let icon { SiteIcon(icons: model.icons, address: icon, title: title, size: 22) }
            else { Image(systemName: symbol ?? "magnifyingglass").foregroundStyle(Design.accent).frame(width: 22) }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body).lineLimit(1)
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14).frame(minHeight: 48).contentShape(Rectangle())
        .hoverEffect(.highlight)
    }

    private func symbol(_ resolution: BrowserInput.Resolution) -> String {
        switch resolution {
        case .address: "arrow.up.right"
        case .shortcut: "bolt"
        case .search: "magnifyingglass"
        }
    }

    private func title(_ resolution: BrowserInput.Resolution) -> String {
        switch resolution {
        case .address(let url): "Go to " + Self.displayHost(url)
        case .shortcut(_, let keyword):
            "Search " + (model.preferences.shortcuts.first { $0.keyword == keyword }?.name ?? keyword) + " for “" + entry.drop { !$0.isWhitespace }.trimmingCharacters(in: .whitespaces) + "”"
        case .search(let query): "Search \(model.preferences.searchEngine.rawValue) for “\(query)”"
        }
    }

    private static func sourceLabel(_ source: BrowserSuggestion.Source) -> String? {
        switch source {
        case .tab: "Switch to Tab"
        case .bookmark: "Bookmark"
        case .history: nil
        }
    }

    // MARK: Buttons

    private func historyButton(backward: Bool) -> some View {
        Button {
            if backward { model.goBack(tab) } else { model.goForward(tab) }
        } label: { BrowserIcon(symbol: backward ? "chevron.left" : "chevron.right") }
        .accessibilityLabel(backward ? "Back" : "Forward")
        .accessibilityIdentifier(backward ? "browser.back" : "browser.forward")
        .disabled(backward ? !model.canGoBack(tab) : !model.canGoForward(tab))
        .contextMenu {
            if let list = view.view?.backForwardList {
                ForEach(Array((backward ? Array(list.backList.reversed()) : list.forwardList).prefix(18).enumerated()), id: \.offset) { _, item in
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
                Button("History", systemImage: "clock") { context.present(.history) }
            }
        }
    }

    private var mediaButton: some View {
        let count = model.discovered[tab]?.count ?? 0
        return Button { model.focus(tab); context.present(.media) } label: { BrowserIcon(symbol: "play.rectangle", count: count, accented: count > 0) }
            .accessibilityLabel("Detected Media").accessibilityValue("\(count) sources")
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
                content.transition(.asymmetric(insertion: .scale(scale: 0.4).combined(with: .opacity).animation(Design.Motion.quick.delay(0.18)),
                                               removal: .opacity.animation(.easeOut(duration: 0.12))))
            }
        }
        .frame(width: shown ? 46 : 0)
    }
}

/// The thin line under the address: grows with the page, runs to its end and fades when it is done.
struct LoadingLine: View {
    let loading: Bool
    let progress: Double
    @State private var value = 0.0
    @State private var shown = false
    @State private var ending: Task<Void, Never>?

    var body: some View {
        GeometryReader { bounds in
            Capsule().fill(LinearGradient(colors: [Design.accent.opacity(0.55), Design.accent], startPoint: .leading, endPoint: .trailing))
                .frame(width: max(0, min(1, value)) * bounds.size.width, height: 2.5)
                .shadow(color: Design.accent.opacity(0.5), radius: 3)
        }
        .frame(height: 2.5)
        .opacity(shown ? 1 : 0)
        .accessibilityHidden(true).allowsHitTesting(false)
        .onChange(of: loading, initial: true) { _, now in
            ending?.cancel()
            if now {
                value = max(0.06, min(0.95, progress))
                withAnimation(Design.Motion.fade) { shown = true }
            } else if shown {
                withAnimation(Design.Motion.fade) { value = 1 }
                ending = Task {
                    try? await Task.sleep(for: .milliseconds(200))
                    guard !Task.isCancelled else { return }
                    withAnimation(Design.Motion.fade) { shown = false }
                }
            }
        }
        .onChange(of: progress) { _, now in
            if loading, now > value { withAnimation(.smooth(duration: 0.45)) { value = min(0.98, now) } }
        }
    }
}

/// Live loading state of one web view for its bar (observed per pane, not by the whole browser). Where
/// Back and Forward lead is the model's to say; their changes here only make the bar ask again.
@MainActor final class WebPageState: ObservableObject {
    @Published private(set) var loading = false
    @Published private(set) var progress = 1.0
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    private(set) weak var view: WKWebView?
    private var observations: [NSKeyValueObservation] = []

    func observe(_ view: WKWebView) {
        guard self.view !== view else { return }
        self.view = view
        observations = [
            view.observe(\.isLoading, options: [.initial, .new]) { [weak self] web, _ in MainActor.assumeIsolated { self?.set(\.loading, web.isLoading) } },
            view.observe(\.estimatedProgress, options: [.initial, .new]) { [weak self] web, _ in MainActor.assumeIsolated { self?.set(\.progress, web.estimatedProgress) } },
            view.observe(\.canGoBack, options: [.initial, .new]) { [weak self] web, _ in MainActor.assumeIsolated { self?.set(\.canGoBack, web.canGoBack) } },
            view.observe(\.canGoForward, options: [.initial, .new]) { [weak self] web, _ in MainActor.assumeIsolated { self?.set(\.canGoForward, web.canGoForward) } },
        ]
    }

    private func set<Value: Equatable>(_ key: ReferenceWritableKeyPath<WebPageState, Value>, _ value: Value) {
        if self[keyPath: key] != value { self[keyPath: key] = value }
    }
}

/// The page menu (page tools, bookmarks, tabs, settings).
struct BrowserPageMenu: View {
    @ObservedObject var model: BrowserModel
    let tab: UUID
    @ObservedObject var view: WebPageState
    let compact: Bool
    let context: BrowserBarContext

    var body: some View {
        Menu {
            let url = model.pageURL(tab)
            Section {
                Button("Bookmarks", systemImage: "book") { context.present(.bookmarks) }.accessibilityIdentifier("menu.bookmarks")
                if url != nil, !model.incognito {
                    let saved = model.bookmark(for: tab) != nil
                    Button(saved ? "Edit Bookmark…" : "Add Bookmark…", systemImage: saved ? "bookmark.fill" : "bookmark") { model.focus(tab); context.present(.addBookmark) }.accessibilityIdentifier("menu.bookmark")
                }
                if !model.incognito { Button("History", systemImage: "clock") { context.present(.history) } }
            }
            if let url {
                Section {
                    ShareLink(item: url) { Label("Share Page", systemImage: "square.and.arrow.up") }
                    Button("Copy Link", systemImage: "link") { UIPasteboard.general.url = url }
                    Button("Print…", systemImage: "printer") { model.printPage(tab) }
                    Menu("Save Page", systemImage: "square.and.arrow.down") {
                        ForEach(WebpageFormat.allCases, id: \.self) { format in
                            Button("Save as \(format.rawValue)") { model.focus(tab); context.present(.downloads); model.savePage(format) }
                        }
                    }
                }
                Section {
                    Button("Find on Page", systemImage: "magnifyingglass") { view.view?.findInteraction?.presentFindNavigator(showingReplace: false) }
                    if model.readerAvailable.contains(tab) || model.readerArticles[tab] != nil {
                        Button(model.readerArticles[tab] != nil ? "Close Reader" : "Show Reader", systemImage: "doc.plaintext") { model.toggleReader(tab) }
                    }
                    BrowserModeButton(model: model, tab: tab)
                    ControlGroup {
                        Button { model.focus(tab); model.zoom(larger: false) } label: { Label("Smaller", systemImage: "minus.magnifyingglass") }
                        Button { model.focus(tab); model.zoom(reset: true) } label: { Text("\(model.options(for: tab)?.zoom ?? 100)%") }
                        Button { model.focus(tab); model.zoom(larger: true) } label: { Label("Larger", systemImage: "plus.magnifyingglass") }
                    }
                    Button("Hide Elements on Page", systemImage: "eye.slash") { model.focus(tab); model.startZapper() }
                        .disabled(model.zapper != nil)
                    Button("Images on Page…", systemImage: "photo.on.rectangle.angled") { model.focus(tab); context.present(.images) }
                        .accessibilityIdentifier("browser.images")
                    // Only for a video that is there to change.
                    if model.playingTabs.contains(tab) {
                        Menu("Video Speed", systemImage: "gauge.with.dots.needle.67percent") { VideoSpeedPicker(model: model, tab: tab) }
                    }
                    if model.mutedTabs.contains(tab) || model.audibleTabs.contains(tab) {
                        Button(model.mutedTabs.contains(tab) ? "Unmute Tab" : "Mute Tab", systemImage: model.mutedTabs.contains(tab) ? "speaker.wave.2" : "speaker.slash") { model.toggleMute(tab) }
                    }
                }
            }
            Section {
                if model.canReopenTab { Button("Reopen Closed Tab", systemImage: "arrow.uturn.backward", action: model.reopenTab) }
                if compact, !model.incognito { Button("Open Incognito", systemImage: "eye.slash", action: model.enterIncognito) }
                Button("Browser Settings", systemImage: "gearshape") { context.present(.settings) }.accessibilityIdentifier("browser.settings")
            }
        } label: { BrowserIcon(symbol: "ellipsis.circle") }
            .accessibilityLabel("Browser actions").accessibilityIdentifier("browser.actions")
    }

}

/// Switches this tab between a website's desktop and mobile version.
private struct BrowserModeButton: View {
    @ObservedObject var model: BrowserModel
    let tab: UUID

    var body: some View {
        let desktop = model.options(for: tab)?.websiteMode == .desktop
        Button(desktop ? "Request Mobile Website" : "Request Desktop Website", systemImage: desktop ? "iphone" : "desktopcomputer") {
            var options = model.tab(tab)?.options ?? BrowserTabOptions()
            options.websiteMode = desktop ? .mobile : .desktop
            model.setTabOptions(options, tab: tab)
        }
    }
}

/// The favorites under the address.
struct BrowserFavoritesBar: View {
    @ObservedObject var model: BrowserModel

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 4) {
                ForEach(model.bookmarks.favorites) { item in
                    if let address = item.address, let url = URL(string: address) {
                        Button { model.loadPage(url) } label: {
                            HStack(spacing: 6) {
                                SiteIcon(icons: model.icons, address: address, title: item.title, size: 15)
                                Text(item.title).font(.footnote).lineLimit(1).frame(maxWidth: 160, alignment: .leading)
                            }
                            .padding(.horizontal, 10).frame(minHeight: 34)
                            .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                            .contentShape(Capsule())
                            .hoverEffect(.highlight)
                        }
                        .buttonStyle(.pressCard)
                        .contextMenu {
                            Button("Open in New Tab", systemImage: "plus.square") { model.openInNewTab(url, background: false) }
                            Button("Open in Background", systemImage: "square.on.square.dashed") { model.openInNewTab(url, background: true) }
                            Button("Copy Link", systemImage: "link") { UIPasteboard.general.url = url }
                            Button("Remove Favorite", systemImage: "star.slash", role: .destructive) { model.deleteBookmark(item.id) }
                        }
                    } else {
                        Menu {
                            ForEach(model.bookmarks.children(of: item.id).filter { !$0.isFolder }) { child in
                                Button(child.title) { if let url = child.address.flatMap(URL.init(string:)) { model.loadPage(url) } }
                            }
                        } label: {
                            Label(item.title, systemImage: "folder").font(.footnote).padding(.horizontal, 10).frame(minHeight: 34)
                                .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                        }
                    }
                }
            }
            .padding(.horizontal, 12).padding(.bottom, 4)
        }
        .scrollIndicators(.hidden)
        .accessibilityIdentifier("browser.favoritesBar")
    }
}

private struct BrowserAddressDrag: ViewModifier {
    let model: BrowserModel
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
                if let text = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty, text.utf8.count <= 2048 {
                    Button(BrowserInput.address(text) != nil ? "Paste and Go" : "Paste and Search", systemImage: "doc.on.clipboard") {
                        model.navigate(text, in: tab)
                    }
                }
                if let url = model.pageURL(tab) {
                    Button("Copy Address", systemImage: "link") { UIPasteboard.general.url = url }
                    Button("Copy Title", systemImage: "textformat") { UIPasteboard.general.string = model.tab(tab)?.title }
                }
            }
        }
    }
}

struct AddressSuggestions {
    let bounds: Anchor<CGRect>
    let content: AnyView
}

struct AddressSuggestionsKey: PreferenceKey {
    static var defaultValue: AddressSuggestions? { nil }

    static func reduce(value: inout AddressSuggestions?, nextValue: () -> AddressSuggestions?) {
        value = nextValue() ?? value
    }
}
