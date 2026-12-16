import Combine
import SwiftUI
import UniformTypeIdentifiers
import WebKit
import FileManagerCore

extension UTType {
    static let browserTabOrder = UTType(exportedAs: "local.personal.filemanager.browser-tab")
}

struct BrowserTabDrag: Codable, Transferable {
    let owner: UUID
    let session: UUID
    let tab: UUID
    var fromAddress = false

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .browserTabOrder)
    }
}

struct BrowserDragActions {
    var update: (BrowserTabDrag, CGPoint) -> Void
    var finish: (BrowserTabDrag, CGPoint) -> Void
    var cancel: (BrowserTabDrag) -> Void
}

struct BrowserTabFramesKey: PreferenceKey {
    static let defaultValue: [UUID: CGRect] = [:]

    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, newer in newer })
    }
}

/// The scroll view gets an ordinary pan on a quick swipe. A stationary touch can
/// lift the tab, after which the long-press recognizer owns the drag until release.
private struct BrowserDragTouch: UIViewRepresentable {
    let item: BrowserTabDrag
    let actions: BrowserDragActions
    let origin: CGPoint
    let select: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(surface: self) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isAccessibilityElement = false
        view.accessibilityElementsHidden = true
        let hold = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.hold(_:)))
        hold.minimumPressDuration = 0.24
        hold.allowableMovement = 8
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tap))
        tap.require(toFail: hold)
        view.addGestureRecognizer(hold)
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) { context.coordinator.surface = self }

    @MainActor final class Coordinator: NSObject {
        var surface: BrowserDragTouch

        init(surface: BrowserDragTouch) { self.surface = surface }

        @objc func tap() { surface.select() }

        @objc func hold(_ gesture: UILongPressGestureRecognizer) {
            let local = gesture.location(in: gesture.view)
            let point = CGPoint(x: local.x + surface.origin.x, y: local.y + surface.origin.y)
            switch gesture.state {
            case .began, .changed: surface.actions.update(surface.item, point)
            case .ended: surface.actions.finish(surface.item, point)
            case .cancelled, .failed: surface.actions.cancel(surface.item)
            default: break
            }
        }
    }
}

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

/// Context menu items for one tab (strip chips, overview cards).
struct BrowserTabActions: View {
    let model: BrowserModel
    let tab: BrowserTab

    var body: some View {
        let index = model.tabs.firstIndex { $0.id == tab.id } ?? 0
        Button("Duplicate Tab", systemImage: "plus.square.on.square") { model.duplicateTab(tab.id) }
            .disabled(model.tabs.count >= BrowserModel.tabLimit)
        Menu("Move to Group", systemImage: "folder") {
            ForEach(model.groups) { group in
                Button { model.setGroup(group.id, for: tab.id) } label: {
                    Label(group.name, systemImage: tab.group == group.id ? "checkmark" : "circle.fill")
                }
            }
            if tab.group != nil { Button("Remove from Group", systemImage: "minus.circle") { model.setGroup(nil, for: tab.id) } }
            Divider()
            Button("New Group…", systemImage: "plus") { model.newGroup("Group \(model.groups.count + 1)", tint: BrowserTabGroup.Tint.allCases[model.groups.count % 10], tabs: [tab.id]) }
                .disabled(model.groups.count >= BrowserTabGroup.maximum)
        }
        if model.mutedTabs.contains(tab.id) || model.audibleTabs.contains(tab.id) {
            Button(model.mutedTabs.contains(tab.id) ? "Unmute Tab" : "Mute Tab", systemImage: model.mutedTabs.contains(tab.id) ? "speaker.wave.2" : "speaker.slash") { model.toggleMute(tab.id) }
        }
        Divider()
        Button("Close Tab", systemImage: "xmark", role: .destructive) { model.closeTab(tab.id) }
        if index > 0 {
            Button("Close Tabs to the Left", systemImage: "arrow.left.to.line", role: .destructive) { model.closeTabs(named: tab.id, scope: .left) }
        }
        if index + 1 < model.tabs.count {
            Button("Close Tabs to the Right", systemImage: "arrow.right.to.line", role: .destructive) { model.closeTabs(named: tab.id, scope: .right) }
        }
        if model.tabs.count > 1 {
            Button("Close Other Tabs", systemImage: "rectangle.on.rectangle.slash", role: .destructive) { model.closeTabs(named: tab.id, scope: .others) }
        }
        Button("Close All Tabs", systemImage: "xmark.square", role: .destructive) { model.closeTabs(named: tab.id, scope: .all) }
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

struct BrowserTabStrip: View {
    @ObservedObject var model: BrowserModel
    var showOverview: () -> Void
    var showGroup: (UUID) -> Void
    var newGroup: () -> Void
    var showFiles: (() -> Void)?
    var lock: (() -> Void)?
    var drag: BrowserDragActions
    var dragTab: UUID?
    var displacement: [UUID: CGFloat]
    @Namespace private var selection

    var body: some View {
        HStack(spacing: 4) {
            if let showFiles {
                Button(action: showFiles) { BrowserIcon(symbol: model.privateLibrary ? "lock.shield" : "folder") }
                    .accessibilityLabel("Files").accessibilityIdentifier("browser.files")
            }
            ScrollViewReader { scroll in
                ScrollView(.horizontal) {
                    HStack(spacing: 5) {
                        ForEach(model.tabs) { tab in
                            BrowserTabChip(model: model, tab: tab, drag: drag, dragging: dragTab == tab.id, selection: selection)
                                .offset(x: displacement[tab.id] ?? 0)
                                .id(tab.id)
                                .arrives(scale: 0.6, anchor: .leading)
                        }
                    }
                    .motion(value: model.tabs.map(\.id))
                    .motion(value: model.visibleTabs)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 2).padding(.vertical, 3)
                }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                .accessibilityIdentifier("browser.tabStrip")
                .onAppear { scroll.scrollTo(model.selectedTab, anchor: .center) }
                .onChange(of: model.selectedTab) { _, id in
                    Design.Motion.run { scroll.scrollTo(id, anchor: .center) }
                }
            }
            NewTabMenu(model: model, newTab: { model.newTab() }, showGroup: showGroup, newGroup: newGroup) { BrowserIcon(symbol: "plus", accented: true) }
                .accessibilityIdentifier("browser.newTab")
            Button(action: showOverview) { BrowserIcon(symbol: "square.grid.2x2", count: model.tabs.count) }
                .accessibilityLabel("Tab overview").accessibilityValue(model.tabs.count.formatted())
                .accessibilityIdentifier("browser.tabs")
            if let lock {
                Button(action: lock) { BrowserIcon(symbol: "lock.fill") }
                    .accessibilityLabel("Lock library").accessibilityIdentifier("browser.lock")
            }
        }
        .buttonStyle(.press)
        .padding(.horizontal, 6)
    }
}

private struct BrowserTabChip: View {
    @ObservedObject var model: BrowserModel
    let tab: BrowserTab
    let drag: BrowserDragActions
    let dragging: Bool
    let selection: Namespace.ID
    @State private var hovering = false

    private var selected: Bool { tab.id == model.selectedTab }
    private var visible: Bool { model.visibleTabs.contains(tab.id) }
    private var sounding: Bool { model.audibleTabs.contains(tab.id) || model.mutedTabs.contains(tab.id) }

    var body: some View {
        let tint = model.group(tab.group)?.tint.color
        HStack(spacing: 0) {
            Button { model.selectTab(tab.id) } label: {
                HStack(spacing: 7) {
                    if let split = model.split, visible {
                        Image(systemName: split.leading == tab.id ? "arrow.left" : "arrow.right")
                            .font(.system(size: 11, weight: selected ? .heavy : .regular))
                            .foregroundStyle(selected ? Design.accent : Color.secondary)
                            .accessibilityLabel(split.leading == tab.id ? "Left pane" : "Right pane")
                    }
                    ZStack {
                        if model.loadingTabs.contains(tab.id) { ProgressView().controlSize(.mini).tint(Design.accent).arrives(scale: 0.5) }
                        else { SiteIcon(icons: model.icons, address: tab.address, title: tab.title, size: 16).arrives(scale: 0.5) }
                    }
                    .frame(width: 16, height: 16)
                    .motion(Design.Motion.quick, value: model.loadingTabs.contains(tab.id))
                    Text(tab.title).font(selected ? .subheadline.weight(.semibold) : .subheadline).lineLimit(1)
                }
                .padding(.leading, 12).padding(.trailing, visible || hovering || sounding ? 2 : 12)
                .frame(minWidth: 96, maxWidth: 232, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .accessibilityLabel(tab.title)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("browser.tab")
            .overlay {
                GeometryReader { geometry in
                    BrowserDragTouch(item: BrowserTabDrag(owner: model.tabDragToken, session: model.selectedSession, tab: tab.id),
                                    actions: drag, origin: geometry.frame(in: .named("browserDrag")).origin,
                                    select: { model.selectTab(tab.id) })
                }
                .accessibilityHidden(true)
            }
            if sounding {
                let muted = model.mutedTabs.contains(tab.id)
                Button { model.toggleMute(tab.id) } label: {
                    Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill").font(.system(size: 11, weight: .semibold))
                        .contentTransition(.symbolEffect(.replace)).foregroundStyle(muted ? Color.secondary : Design.accent)
                        .frame(width: 30, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel(muted ? "Unmute \(tab.title)" : "Mute \(tab.title)").accessibilityIdentifier("browser.tab.sound")
                .arrives(scale: 0.5)
            }
            if visible || hovering {
                Button { model.closeTab(tab.id) } label: {
                    Image(systemName: "xmark").font(.system(size: 11, weight: .bold)).foregroundStyle(.secondary)
                        .frame(width: 34, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("Close \(tab.title)").accessibilityIdentifier("browser.tab.close")
                .arrives(scale: 0.5)
            }
        }
        .buttonStyle(.press)
        .background {
            RoundedRectangle(cornerRadius: 12).fill(visible && !selected ? Design.panel.opacity(0.6) : Color(uiColor: .tertiarySystemFill))
            if selected {
                // One highlight that travels from tab to tab.
                RoundedRectangle(cornerRadius: 12).fill(Design.panel)
                    .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(Design.accent.opacity(0.35), lineWidth: 1) }
                    .matchedGeometryEffect(id: "selected", in: selection)
            }
        }
        .overlay(alignment: .bottom) {
            if let tint { Capsule().fill(tint).frame(height: 3).padding(.horizontal, 10).allowsHitTesting(false) }
        }
        .motion(Design.Motion.quick, value: tint)
        .opacity(dragging ? 0.12 : 1)
        .onHover { hovering = $0 }
        .motion(Design.Motion.quick, value: hovering)
        .motion(Design.Motion.quick, value: sounding)
        .background {
            GeometryReader { proxy in
                Color.clear.preference(key: BrowserTabFramesKey.self, value: [tab.id: proxy.frame(in: .named("browserDrag"))])
            }
        }
    }
}

/// Everything a pane's address bar needs from the browser view.
struct BrowserBarContext {
    var focusedAddress: FocusState<UUID?>.Binding
    var present: (BrowserPanel) -> Void
    var showOverview: () -> Void
    var sitePopover: Binding<UUID?>
    var drag: BrowserDragActions
    var swipeTabs: (UUID, TabSwipePhase) -> Void
}

/// One pane's bar: back, forward, the address pill (site controls, host or field, Reader, reload),
/// detected media and the page menu. In compact single-pane layouts a second row holds the rest.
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
            if style == .wide { historyButton(backward: false) }
            BrowserSessionMenu(model: model, compact: style != .wide, present: context.present)
            addressPill.layoutPriority(1)
            if tab == model.selectedTab, let center = model.downloads {
                DownloadsButton(center: center) { context.present(.downloads) }
                    .anchorPreference(key: BrowserPanelAnchors.self, value: .bounds) { [BrowserPanelAnchor(panel: .downloads, tab: tab): $0] }
            }
            if style != .split { mediaButton }
            BrowserPageMenu(model: model, tab: tab, view: view, compact: style == .compact, context: context)
                .anchorPreference(key: BrowserPanelAnchors.self, value: .bounds) {
                    style == .split ? [BrowserPanelAnchor(panel: .media, tab: tab): $0] : [:]
                }
        }
        .buttonStyle(.press)
        .padding(.horizontal, style == .compact ? 8 : 10).padding(.vertical, 4)
        .overlay(alignment: .bottomLeading) { LoadingLine(loading: view.loading, progress: view.progress) }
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
            Button { model.focus(tab); context.sitePopover.wrappedValue = tab } label: { ShieldButtonLabel(model: model, tab: tab) }
                .accessibilityIdentifier("browser.siteControls")
                .popover(isPresented: Binding(get: { context.sitePopover.wrappedValue == tab }, set: { if !$0 { context.sitePopover.wrappedValue = nil } }),
                         arrowEdge: .top) {
                    BrowserSitePanel(model: model, close: { context.sitePopover.wrappedValue = nil })
                        .frame(minWidth: 380, idealWidth: 420, minHeight: 520, idealHeight: 640)
                }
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
            } else if style != .split {
                if model.readerAvailable.contains(tab) || model.readerArticles[tab] != nil {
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
        .modifier(BrowserAddressDrag(model: model, tab: tab, actions: context.drag, edit: editAddress))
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
        .disabled(backward ? !(view.canGoBack || model.readerArticles[tab] != nil) : !view.canGoForward)
        .contextMenu {
            if let web = view.view {
                let entries = backward ? Array(web.backForwardList.backList.reversed()) : web.backForwardList.forwardList
                ForEach(Array(entries.prefix(18).enumerated()), id: \.offset) { _, item in
                    Button(item.title.flatMap { $0.isEmpty ? nil : $0 } ?? item.url.host ?? "Page") { model.go(to: item, in: tab) }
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
            .anchorPreference(key: BrowserPanelAnchors.self, value: .bounds) { [BrowserPanelAnchor(panel: .media, tab: tab): $0] }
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

/// Live loading state of one web view for its bar (observed per pane, not by the whole browser).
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
            Button("Detected Media", systemImage: "play.rectangle") { model.focus(tab); context.present(.media) }
            Button("Forward", systemImage: "chevron.forward") { model.goForward(tab) }.disabled(!view.canGoForward)
            if model.pageURL(tab) != nil {
                Button("Reload", systemImage: "arrow.clockwise") { model.reload(tab) }
            }
            let url = model.pageURL(tab)
            if compact {
                if !model.incognito { Button("Open Incognito", systemImage: "eye.slash", action: model.enterIncognito) }
            }
            if let url {
                Section {
                    if !model.incognito {
                        Button(model.isBookmarked ? "Remove Bookmark" : "Add to Favorites", systemImage: model.isBookmarked ? "star.slash" : "star") {
                            model.focus(tab); model.toggleBookmark()
                        }
                        Button("Add Bookmark…", systemImage: "bookmark") { model.focus(tab); context.present(.addBookmark) }
                    }
                    ShareLink(item: url) { Label("Share Page", systemImage: "square.and.arrow.up") }
                    Button("Copy Link", systemImage: "link") { UIPasteboard.general.url = url }
                }
                Section {
                    Button("Find on Page", systemImage: "magnifyingglass") { view.view?.findInteraction?.presentFindNavigator(showingReplace: false) }
                    if model.readerAvailable.contains(tab) || model.readerArticles[tab] != nil {
                        Button(model.readerArticles[tab] != nil ? "Close Reader" : "Show Reader", systemImage: "doc.plaintext") { model.toggleReader(tab) }
                    }
                    let options = model.options(for: tab)
                    Button(options?.websiteMode == .desktop ? "Request Mobile Website" : "Request Desktop Website",
                           systemImage: options?.websiteMode == .desktop ? "iphone" : "desktopcomputer") {
                        model.setTabOptions(Self.flipped(model.tab(tab)?.options, current: options?.websiteMode ?? .desktop), tab: tab)
                    }
                    ControlGroup {
                        Button { model.focus(tab); model.zoom(larger: false) } label: { Label("Smaller", systemImage: "minus.magnifyingglass") }
                        Button { model.focus(tab); model.zoom(reset: true) } label: { Text("\(options?.zoom ?? 100)%") }
                        Button { model.focus(tab); model.zoom(larger: true) } label: { Label("Larger", systemImage: "plus.magnifyingglass") }
                    }
                    Button("Hide Elements on Page", systemImage: "eye.slash") { model.focus(tab); model.startZapper() }
                        .disabled(model.zapper != nil)
                    Button("Images on Page…", systemImage: "photo.on.rectangle.angled") { model.focus(tab); context.present(.images) }
                        .accessibilityIdentifier("browser.images")
                    Menu("Video Speed", systemImage: "gauge.with.dots.needle.67percent") {
                        Picker("Video Speed", selection: Binding(get: { model.pageSpeeds[tab] ?? 1 }, set: { model.setPageSpeed($0, tab: tab) })) {
                            ForEach(BrowserModel.pageSpeedChoices, id: \.self) { Text($0 == 1 ? "Normal" : $0.formatted() + "×").tag($0) }
                        }
                    }
                    Button(model.mutedTabs.contains(tab) ? "Unmute Tab" : "Mute Tab", systemImage: model.mutedTabs.contains(tab) ? "speaker.wave.2" : "speaker.slash") { model.toggleMute(tab) }
                    Menu("Save Page", systemImage: "square.and.arrow.down") {
                        ForEach(WebpageFormat.allCases, id: \.self) { format in
                            Button("Save as \(format.rawValue)") { model.focus(tab); context.present(.downloads); model.savePage(format) }
                        }
                    }
                }
            }
            Section {
                Button("Bookmarks", systemImage: "book") { context.present(.bookmarks) }
                if !model.incognito { Button("History", systemImage: "clock") { context.present(.history) } }
                Button("Reopen Closed Tab", systemImage: "arrow.uturn.backward", action: model.reopenTab).disabled(!model.canReopenTab)
                Button("Close Tab", systemImage: "xmark") { model.closeTab(tab) }
            }
            Button("Browser Settings", systemImage: "gearshape") { context.present(.settings) }.accessibilityIdentifier("browser.settings")
        } label: { BrowserIcon(symbol: "ellipsis.circle") }
            .accessibilityLabel("Browser actions").accessibilityIdentifier("browser.actions")
    }

    static func flipped(_ options: BrowserTabOptions?, current: BrowserWebsiteMode) -> BrowserTabOptions? {
        var value = options ?? BrowserTabOptions()
        value.websiteMode = current == .desktop ? .mobile : .desktop
        return value.isEmpty ? nil : value
    }
}

/// The slim bar while reading: the host; tap for the full bars.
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
                            Button("Remove from Favorites", systemImage: "star.slash", role: .destructive) { model.deleteBookmark(item.id) }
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
    let actions: BrowserDragActions
    let edit: () -> Void

    func body(content: Content) -> some View {
        if model.visibleTabs.count > 1 {
            content.overlay {
                GeometryReader { geometry in
                    BrowserDragTouch(item: BrowserTabDrag(owner: model.tabDragToken, session: model.selectedSession,
                                                          tab: tab, fromAddress: true),
                                     actions: actions, origin: geometry.frame(in: .named("browserDrag")).origin, select: edit)
                }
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
