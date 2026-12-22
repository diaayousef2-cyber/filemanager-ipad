import SwiftUI
import FileManagerCore

/// Every tab of the session as a card with a picture of its page: search, filter by group, drag a card
/// to reorder or onto a group, swipe it sideways (or tap ✕) to close, and recently closed tabs at the end.
/// The page shrinks into its card when the overview opens, and the chosen card grows back into a page.
struct TabOverview: View {
    @ObservedObject var model: BrowserModel
    @ObservedObject private var snapshots: BrowserSnapshotCache
    let request: OverviewRequest
    /// Where a tab's page shows, in the browser's space.
    let page: (UUID) -> CGRect
    var close: () -> Void
    @State private var query = ""
    @State private var filter: UUID?
    @State private var draft: TabGroupDraft?
    @State private var hero: Hero?
    @State private var shown = false
    @State private var closing = false
    @State private var frames = CardFrames()
    @FocusState private var searching: Bool
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The page on its way between its full size and its card.
    private struct Hero {
        let tab: UUID?
        let picture: UIImage?
        var frame: CGRect
        var corner: CGFloat
    }

    /// Where the cards' pictures are. Not observed: it changes with every scrolled point.
    @MainActor private final class CardFrames {
        var cards: [UUID: CGRect] = [:]
        var newTab = CGRect.zero
    }

    init(model: BrowserModel, request: OverviewRequest, page: @escaping (UUID) -> CGRect, close: @escaping () -> Void) {
        self.model = model
        snapshots = model.snapshots
        self.request = request
        self.page = page
        self.close = close
        if let picture = request.picture {
            _hero = State(initialValue: Hero(tab: request.tab, picture: picture, frame: page(request.tab), corner: 0))
        }
    }

    private var cards: [BrowserTab] {
        model.tabs.filter { tab in
            (filter == nil || tab.group == filter) &&
            (query.isEmpty || tab.title.localizedCaseInsensitiveContains(query) || tab.address.localizedCaseInsensitiveContains(query))
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            groupBar
            grid
        }
        .opacity(shown ? 1 : 0)
        .background { Design.canvas.ignoresSafeArea().opacity(shown ? 1 : 0) }
        .overlay(alignment: .topLeading) { if let hero { heroView(hero) } }
        .sheet(item: $draft) { draft in
            TabGroupEditor(model: model, draft: draft) { self.draft = nil }
        }
        .onChange(of: model.groups.map(\.id)) { _, groups in if let filter, !groups.contains(filter) { self.filter = nil } }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { finish() }
        .accessibilityIdentifier("browser.overview")
    }

    // MARK: Moving between page and card

    private func heroView(_ hero: Hero) -> some View {
        let width = max(1, hero.frame.width), height = max(1, hero.frame.height)
        return ZStack(alignment: .top) {
            Color(uiColor: .systemBackground)
            if let picture = hero.picture {
                Image(uiImage: picture).resizable().scaledToFill().frame(width: width, height: height, alignment: .top)
            }
        }
        .frame(width: width, height: height, alignment: .top)
        .clipShape(RoundedRectangle(cornerRadius: hero.corner))
        .shadow(color: .black.opacity(hero.corner > 0 ? 0.18 : 0), radius: 14, y: 5)
        .offset(x: hero.frame.minX, y: hero.frame.minY)
        .allowsHitTesting(false).accessibilityHidden(true)
    }

    /// Once the cards have their places, the page moves into its own.
    private func arrive(_ scroll: ScrollViewProxy) async {
        if cards.contains(where: { $0.id == request.tab }) { scroll.scrollTo(request.tab, anchor: .center) }
        try? await Task.sleep(for: .milliseconds(34))
        guard !closing else { return }
        guard !reduceMotion, hero != nil, let card = frames.cards[request.tab], card.height > 1 else {
            withAnimation(Design.Motion.fade) { shown = true; hero = nil }
            return
        }
        Design.Motion.run(Design.Motion.zoom) {
            shown = true
            hero?.frame = CardMetrics.picture(in: card)
            hero?.corner = CardMetrics.corner
        } then: { if !closing { hero = nil } }
    }

    /// Opens a tab: its card grows into the page.
    private func open(_ id: UUID) { leave(from: frames.cards[id].map(CardMetrics.picture), to: id) { model.selectTab(id) } }

    private func openNew() {
        guard model.tabs.count < BrowserModel.tabLimit, filter == nil || model.group(filter) != nil else { return }
        let group = filter
        leave(from: frames.newTab, to: nil) { model.newTab(group: group) }
    }

    /// Back to the page that was open (or the one that took its place).
    private func finish() { open(model.selectedTab) }

    private func leave(from card: CGRect?, to tab: UUID?, _ select: () -> Void) {
        guard !closing else { return }
        closing = true
        searching = false
        let picture = tab.flatMap { snapshots.full($0) }
        // The page under the overview changes at once, out of sight.
        var quiet = Transaction()
        quiet.disablesAnimations = true
        withTransaction(quiet, select)
        let target = page(model.selectedTab)
        guard !reduceMotion, let card, card.height > 1, card.intersects(target.insetBy(dx: -80, dy: -80)) else {
            withAnimation(Design.Motion.fade) { shown = false; hero = nil }
            close()
            return
        }
        withTransaction(quiet) { hero = Hero(tab: tab, picture: picture, frame: card, corner: CardMetrics.corner) }
        Task {
            // One frame with the page in its card, so the movement has a start.
            try? await Task.sleep(for: .milliseconds(16))
            Design.Motion.run(Design.Motion.zoom) {
                shown = false
                hero?.frame = target
                hero?.corner = 0
            } then: { close() }
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: Design.Space.xs) {
            Text(model.sessions[model.sessionIndex].name).font(.headline).lineLimit(1).padding(.leading, Design.Space.m)
                .accessibilityAddTraits(.isHeader)
            searchField
            Button(action: openNew) { BrowserIcon(symbol: "plus", accented: true) }
                .accessibilityLabel(model.group(filter).map { "New tab in \($0.name)" } ?? "New tab").disabled(model.tabs.count >= BrowserModel.tabLimit)
            .accessibilityIdentifier("overview.add")
            Menu {
                Button("Group Tabs by Website", systemImage: "rectangle.3.group") { Design.Motion.run { model.groupTabsByWebsite() } }
                    .disabled(model.tabs.count < 2)
                Button("Close Duplicate Tabs", systemImage: "square.on.square.dashed") { model.closeDuplicateTabs() }
                    .disabled(model.duplicateTabs.isEmpty)
                if model.tabs.count > 1 {
                    Button("Close Other Tabs", systemImage: "rectangle.on.rectangle.slash", role: .destructive) { model.closeTabs(named: model.selectedTab, scope: .others) }
                    Button("Close All Tabs", systemImage: "xmark.square", role: .destructive) { model.closeTabs(named: model.selectedTab, scope: .all) }
                }
            } label: { BrowserIcon(symbol: "ellipsis.circle") }
                .accessibilityLabel("Tab overview actions")
            Button(action: finish) {
                Text("Done").font(.body.weight(.semibold)).foregroundStyle(Design.accent).frame(minWidth: 64, minHeight: 46).contentShape(Rectangle())
            }
            .keyboardShortcut(.cancelAction).accessibilityIdentifier("overview.done")
            VaultChromeButton(id: "browser.lock")
        }
        .buttonStyle(.press)
        .padding(.horizontal, Design.Space.s).padding(.vertical, Design.Space.xs)
        .background(.bar)
    }

    private var searchField: some View {
        HStack(spacing: Design.Space.s) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField("Search tabs", text: $query).focused($searching).submitLabel(.search)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .onSubmit { if cards.count == 1, let only = cards.first { open(only.id) } }
                .accessibilityIdentifier("overview.search")
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary).frame(width: 36, height: 44).contentShape(Rectangle()) }
                    .accessibilityLabel("Clear search").arrives(scale: 0.6)
            }
        }
        .padding(.leading, Design.Space.m)
        .frame(maxWidth: 460, minHeight: 44)
        .background(Design.panel, in: RoundedRectangle(cornerRadius: Design.Radius.tile))
        .motion(Design.Motion.quick, value: query.isEmpty)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, Design.Space.s)
    }

    // MARK: Groups

    private func show(group: UUID?) { Design.Motion.run { filter = group } }

    private var groupBar: some View {
        ScrollView(.horizontal) {
            HStack(spacing: Design.Space.s) {
                chip("All Tabs", tint: Design.accent, count: model.tabs.count, selected: filter == nil) { show(group: nil) }
                ForEach(model.groups) { group in
                    chip(group.name, tint: group.tint.color, count: model.tabs.count { $0.group == group.id }, selected: filter == group.id) { show(group: group.id) }
                        .contextMenu {
                            Button("Edit Group…", systemImage: "pencil") { draft = TabGroupDraft(editing: group, in: model) }
                            Button("Ungroup Tabs", systemImage: "folder.badge.minus") { Design.Motion.run { model.deleteGroup(group.id, closingTabs: false) } }
                            Button("Close Group’s Tabs", systemImage: "xmark", role: .destructive) { Design.Motion.run { model.deleteGroup(group.id, closingTabs: true) } }
                        }
                        .dropDestination(for: BrowserTabDrag.self) { items, _ in
                            guard let item = items.first, model.ownsDrag(item), !item.fromAddress else { return false }
                            Design.Motion.run { model.setGroup(group.id, for: item.tab) }
                            return true
                        }
                        .arrives(scale: 0.7)
                }
                Button { draft = TabGroupDraft(model) } label: {
                    Label("New Group", systemImage: "plus").font(.subheadline.weight(.semibold)).foregroundStyle(Design.accent)
                        .padding(.horizontal, 14).frame(minHeight: 44)
                        .overlay { Capsule().strokeBorder(Design.accent.opacity(0.35), style: StrokeStyle(lineWidth: 1.5, dash: [6, 5])) }
                        .contentShape(Capsule())
                }
                .buttonStyle(.pressCard).disabled(model.groups.count >= BrowserTabGroup.maximum)
                .accessibilityIdentifier("overview.newGroup")
            }
            .padding(.horizontal, 20).padding(.top, Design.Space.m)
        }
        .scrollIndicators(.hidden)
        .motion(value: model.groups)
    }

    private func chip(_ title: String, tint: Color, count: Int, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Circle().fill(tint).frame(width: 9, height: 9)
                Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
                Text(count.formatted()).font(.caption.weight(.semibold)).foregroundStyle(.secondary).monospacedDigit()
                    .contentTransition(.numericText(value: Double(count)))
            }
            .padding(.horizontal, 14).frame(minWidth: 112, minHeight: 44)
            .background(selected ? tint.opacity(0.18) : Color(uiColor: .tertiarySystemFill), in: Capsule())
            .overlay { Capsule().strokeBorder(tint.opacity(selected ? 0.6 : 0), lineWidth: 1.5) }
            .contentShape(Capsule())
        }
        .buttonStyle(.pressCard)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("overview.group")
    }

    // MARK: Cards

    private var grid: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: sizeClass == .compact ? 150 : 210, maximum: 340), spacing: 16)], spacing: 18) {
                        ForEach(cards) { tab in
                            TabCard(model: model, snapshots: snapshots, tab: tab, hidden: hero != nil && hero?.tab == tab.id, open: { open(tab.id) }, newGroup: { draft = TabGroupDraft(model, members: [tab.id]) })
                                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("browserDrag")) } action: { frames.cards[tab.id] = $0 }
                                .id(tab.id)
                                .arrives(scale: 0.8)
                        }
                        if query.isEmpty { newTabCard.arrives(scale: 0.8) }
                    }
                    if cards.isEmpty, !query.isEmpty { ContentUnavailableView.search(text: query).arrives(scale: 0.96) }
                    if query.isEmpty, filter == nil, !model.recentlyClosedTabs.isEmpty { recentlyClosed.arrives(y: 16) }
                }
                .padding(20)
                .motion(value: cards.map(\.id))
                .motion(value: model.recentlyClosedTabs.map(\.id))
            }
            .scrollDismissesKeyboard(.immediately)
            .task { await arrive(scroll) }
        }
    }

    /// The same card as a tab's, so it lines up with the others at every width.
    private var newTabCard: some View {
        Button(action: openNew) {
            CardShell(fill: Design.accent.opacity(0.08)) { Color.clear } picture: { Color.clear }
                .overlay {
                    VStack(spacing: 10) {
                        Image(systemName: "plus").font(.system(size: 30, weight: .medium))
                        Text("New Tab").font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(Design.accent)
                }
                .overlay {
                    RoundedRectangle(cornerRadius: Design.Radius.tile)
                        .strokeBorder(Design.accent.opacity(0.35), style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
                }
                .contentShape(RoundedRectangle(cornerRadius: Design.Radius.tile))
        }
        .buttonStyle(.pressCard).accessibilityLabel("New tab")
        .disabled(model.tabs.count >= BrowserModel.tabLimit)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("browserDrag")) } action: { frames.newTab = $0 }
        .accessibilityIdentifier("overview.newTab")
    }

    // MARK: Recently closed

    private var recentlyClosed: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Recently Closed").font(.headline)
            ForEach(model.recentlyClosedTabs.prefix(8)) { closed in
                let tab = closed.tab
                Button { leave(from: nil, to: nil) { model.reopen(closed) } } label: {
                    HStack(spacing: 10) {
                        SiteIcon(icons: model.icons, address: tab.address, title: tab.title, size: 20)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(tab.title).font(.subheadline.weight(.medium)).lineLimit(1)
                            Text(URL(string: tab.address)?.host ?? tab.address).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "arrow.uturn.backward").foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12).frame(minHeight: 48)
                    .background(Design.panel, in: RoundedRectangle(cornerRadius: Design.Radius.control))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.pressCard)
                .arrives(y: -10)
            }
        }
        .frame(maxWidth: 640, alignment: .leading)
    }
}

/// The measures every card of the overview shares.
private enum CardMetrics {
    static let inset: CGFloat = 2, title: CGFloat = 40
    static let corner = Design.Radius.tile - inset

    /// The picture's part of a card.
    static func picture(in card: CGRect) -> CGRect {
        CGRect(x: card.minX + inset, y: card.minY + inset + title, width: card.width - inset * 2, height: max(0, card.height - title - inset * 2))
    }
}

/// A title row over a 4:3 picture.
private struct CardShell<Title: View, Picture: View>: View {
    var fill: Color
    @ViewBuilder var title: Title
    @ViewBuilder var picture: Picture

    var body: some View {
        VStack(spacing: 0) {
            title.frame(maxWidth: .infinity).frame(height: CardMetrics.title)
            Color.clear.aspectRatio(4 / 3, contentMode: .fit)
                .overlay(alignment: .top) { picture }
                .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: CardMetrics.corner, bottomTrailingRadius: CardMetrics.corner))
        }
        .padding(CardMetrics.inset)
        .background(fill, in: RoundedRectangle(cornerRadius: Design.Radius.tile))
    }
}

/// What a tab shows, from its last picture, or its icon and name when there is none.
struct TabPicture: View {
    @ObservedObject var model: BrowserModel
    @ObservedObject var snapshots: BrowserSnapshotCache
    let tab: BrowserTab
    var full = true

    var body: some View {
        GeometryReader { space in
            ZStack(alignment: .top) {
                Color(uiColor: .systemBackground)
                if let image = full ? snapshots.full(tab.id) : snapshots.images[tab.id] {
                    Image(uiImage: image).resizable().scaledToFill()
                        .frame(width: space.size.width, height: space.size.height, alignment: .top).clipped()
                } else {
                    VStack(spacing: 8) {
                        SiteIcon(icons: model.icons, address: tab.address, title: tab.title, size: 44)
                        Text(URL(string: tab.address)?.host ?? "New Tab").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .frame(width: space.size.width, height: space.size.height)
                }
            }
        }
    }
}

/// One tab: its picture, icon, title, actions menu and close button. Drag to reorder; swipe sideways to close.
/// (Actions are a menu button, not a long-press menu, so the long-press stays free for dragging.)
private struct TabCard: View {
    @ObservedObject var model: BrowserModel
    @ObservedObject var snapshots: BrowserSnapshotCache
    let tab: BrowserTab
    /// Its page is still on the way into the card.
    let hidden: Bool
    var open: () -> Void
    var newGroup: () -> Void
    @State private var swipe: CGFloat = 0
    @State private var target = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let selected = tab.id == model.selectedTab
        let tint = model.group(tab.group)?.tint.color
        CardShell(fill: tint?.opacity(0.18) ?? Design.panel) { title } picture: { picture(selected) }
            .overlay {
                RoundedRectangle(cornerRadius: Design.Radius.tile)
                    .strokeBorder(target || selected ? Design.accent.opacity(target ? 1 : 0.9) : Color.primary.opacity(0.08), lineWidth: selected || target ? 3 : 1)
                    .allowsHitTesting(false)
            }
            .shadow(color: .black.opacity(0.08), radius: 8, y: 3)
            .scaleEffect(target && !reduceMotion ? 1.03 : 1)
            .motion(Design.Motion.quick, value: target)
            .motion(Design.Motion.quick, value: selected)
            .offset(x: swipe)
            .rotationEffect(.degrees(reduceMotion ? 0 : Double(swipe) / 60), anchor: .bottom)
            .opacity(1 - min(0.7, abs(swipe) / 300))
            .simultaneousGesture(DragGesture(minimumDistance: 24).onChanged { value in
                guard abs(value.translation.width) > abs(value.translation.height) * 1.4 else { return }
                swipe = value.translation.width
            }.onEnded { value in
                if swipe != 0, abs(swipe) > 120 || abs(value.predictedEndTranslation.width) > 280 {
                    Design.Motion.run(Design.Motion.quick) { swipe = swipe < 0 ? -600 : 600 } then: { model.closeTab(tab.id) }
                } else {
                    Design.Motion.run(Design.Motion.lift) { swipe = 0 }
                }
            })
            .draggable(BrowserTabDrag(owner: model.tabDragToken, session: model.selectedSession, tab: tab.id)) {
                Label(tab.title, systemImage: "globe").padding(12).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
            .dropDestination(for: BrowserTabDrag.self) { payload, point in
                guard payload.count == 1, let item = payload.first, model.ownsDrag(item), !item.fromAddress else { return false }
                return model.moveTab(item.tab, beside: tab.id, after: point.x > 100)
            } isTargeted: { target = $0 }
            .accessibilityAction(named: "Close") { model.closeTab(tab.id) }
    }

    private var title: some View {
        HStack(spacing: 8) {
            SiteIcon(icons: model.icons, address: tab.address, title: tab.title, size: 18)
            Text(tab.title).font(.subheadline.weight(.semibold)).lineLimit(1)
            Spacer(minLength: 0)
            Menu { BrowserTabActions(model: model, tab: tab, newGroup: newGroup) } label: {
                Image(systemName: "ellipsis").font(.system(size: 13, weight: .bold)).foregroundStyle(.secondary)
                    .frame(width: 36, height: 40).contentShape(Rectangle())
            }
            .accessibilityLabel("Actions for \(tab.title)").accessibilityIdentifier("overview.actions")
            Button { model.closeTab(tab.id) } label: {
                Image(systemName: "xmark").font(.system(size: 12, weight: .bold)).foregroundStyle(.secondary)
                    .frame(width: 40, height: 40).contentShape(Rectangle())
            }
            .accessibilityLabel("Close \(tab.title)").accessibilityIdentifier("overview.close")
        }
        .buttonStyle(.press)
        .padding(.leading, 12)
    }

    private func picture(_ selected: Bool) -> some View {
        Button(action: open) {
            TabPicture(model: model, snapshots: snapshots, tab: tab, full: false)
                .opacity(hidden ? 0 : 1)
                .contentShape(Rectangle())
        }
        .buttonStyle(.pressCard)
        .accessibilityLabel(tab.title)
        .accessibilityHint("Opens the tab")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("overview.card")
    }
}
