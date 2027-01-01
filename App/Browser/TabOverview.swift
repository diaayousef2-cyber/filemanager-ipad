import SwiftUI
import FileManagerCore

/// Every tab of the session as a card with a picture of its page: search, filter by group, drag a card
/// to reorder or onto a group, swipe it sideways (or tap ✕) to close, and recently closed tabs at the end.
/// A search also finds tabs of other sessions. The page shrinks into its card when the overview opens, and the chosen
/// card grows back into a page.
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
    @State private var choosing = false
    @State private var hero: Hero?
    /// How much of the overview shows, from 0 to 1.
    @State private var shown: CGFloat = 0
    /// The page and the overview follow the finger (`OverviewPull`).
    @State private var gripped = false
    @State private var closing = false
    @State private var frames = CardFrames()
    @State private var added = 0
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
        (model.pinnedTabs + model.stripTabs).filter { tab in
            (filter == nil || tab.group == filter) &&
            (query.isEmpty || tab.title.localizedCaseInsensitiveContains(query) || tab.address.localizedCaseInsensitiveContains(query))
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            groupBar
            if let error = model.error {
                NoticeBanner(error, symbol: "exclamationmark.circle", tone: .warning) { model.error = nil }
                    .accessibilityIdentifier("browser.panelError")
            }
            grid
        }
        .opacity(visible)
        .background { PageBackground(tint: model.group(filter)?.tint.color ?? model.tint).opacity(visible) }
        .overlay {
            if let hero {
                // frame origins are measured in physical browser coordinates, not leading/trailing.
                ZStack(alignment: .topLeading) { Color.clear; heroView(pulled(hero)) }
                    .environment(\.layoutDirection, .leftToRight).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .allowsHitTesting(!closing)
        .onChange(of: request.pull?.outcome) { _, outcome in if let outcome, gripped { release(outcome) } }
        .sheet(item: $draft) { draft in
            TabGroupEditor(model: model, draft: draft) { self.draft = nil }
        }
        .sheet(isPresented: $choosing) { ReadingTabChooser(model: model) { choosing = false } }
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
            Design.canvas
            if let picture = hero.picture {
                Image(uiImage: picture).resizable().scaledToFill().frame(width: width, height: height, alignment: .top)
            }
        }
        .frame(width: width, height: height, alignment: .top)
        .clipShape(.rounded(hero.corner))
        .elevation(hero.corner > 0 ? .floating : .flat)
        .offset(x: hero.frame.minX, y: hero.frame.minY)
        .allowsHitTesting(false).accessibilityHidden(true)
    }

    private var visible: CGFloat { gripped ? request.pull?.progress ?? shown : shown }

    /// The page where the finger has it, between its full size and its card.
    private func pulled(_ hero: Hero) -> Hero {
        guard gripped, let share = request.pull?.progress, let card = frames.cards[request.tab], card.height > 1 else { return hero }
        let from = page(request.tab), to = CardMetrics.picture(in: card)
        func between(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * share }
        return Hero(tab: hero.tab, picture: hero.picture, frame: CGRect(x: between(from.minX, to.minX), y: between(from.minY, to.minY), width: between(from.width, to.width), height: between(from.height, to.height)),
                    corner: between(0, CardMetrics.corner))
    }

    /// The finger let go: the rest of the way, in either direction, with its speed.
    private func release(_ outcome: OverviewPull.Outcome) {
        guard !closing else { return }
        let card = frames.cards[request.tab]
        if !outcome.open { closing = true }
        Design.Motion.release(.zoom, velocity: outcome.velocity, distance: outcome.rest) {
            gripped = false
            shown = outcome.open ? 1 : 0
            if outcome.open { if let card { hero?.frame = CardMetrics.picture(in: card) }; hero?.corner = CardMetrics.corner }
            else { hero?.frame = page(request.tab); hero?.corner = 0 }
        } then: {
            if !outcome.open { close() } else if !closing { hero = nil }
        }
    }

    /// Once the cards have their places, the page moves into its own.
    private func arrive(_ scroll: ScrollViewProxy) async {
        if cards.contains(where: { $0.id == request.tab }) { scroll.scrollTo(request.tab, anchor: .center) }
        try? await Task.sleep(for: .milliseconds(34))
        guard !closing else { return }
        if let pull = request.pull, !reduceMotion {
            // Already on its way: caught up with quickly, then it is held.
            if pull.outcome == nil { Design.Motion.run(Design.Motion.track) { gripped = true }; return }
            if pull.outcome?.open == false { closing = true; close(); return }
        }
        guard !reduceMotion, hero != nil, let card = frames.cards[request.tab], card.height > 1 else {
            withAnimation(Design.Motion.fade) { shown = 1; hero = nil }
            return
        }
        Design.Motion.run(Design.Motion.zoom) {
            shown = 1
            hero?.frame = CardMetrics.picture(in: card)
            hero?.corner = CardMetrics.corner
        } then: { if !closing { hero = nil } }
    }

    /// Opens a tab: its card grows into the page.
    private func open(_ id: UUID) {
        leave(from: frames.cards[id].map(CardMetrics.picture), to: id) {
            model.selectTab(id)
            return model.selectedTab == id
        }
    }

    private func openNew() {
        guard model.hasRoom, filter == nil || model.group(filter) != nil else { return }
        let group = filter
        leave(from: frames.newTab, to: nil) {
            let previous = model.selectedTab
            model.newTab(group: group)
            return model.selectedTab != previous
        }
    }

    /// Back to the page that was open (or the one that took its place).
    private func finish() { open(model.selectedTab) }

    private func leave(from card: CGRect?, to tab: UUID?, _ select: () -> Bool) {
        guard !closing else { return }
        let picture = tab.flatMap { snapshots.full($0) }
        // The page under the overview changes at once, out of sight.
        var quiet = Transaction()
        quiet.disablesAnimations = true
        // A cross-window move can be busy, a search row stale, or a reopen at capacity.
        // Keep the overview and its search alive when no navigation actually occurred.
        guard withTransaction(quiet, select) else { return }
        closing = true
        searching = false
        let target = page(model.selectedTab)
        guard !reduceMotion, let card, card.height > 1, card.intersects(target.insetBy(dx: -80, dy: -80)) else {
            Design.Motion.run(Design.Motion.fade) { shown = 0; hero = nil } then: { close() }
            return
        }
        withTransaction(quiet) { hero = Hero(tab: tab, picture: picture, frame: card, corner: CardMetrics.corner) }
        Task {
            // One frame with the page in its card, so the movement has a start.
            try? await Task.sleep(for: .milliseconds(16))
            Design.Motion.run(Design.Motion.zoom) {
                shown = 0
                hero?.frame = target
                hero?.corner = 0
            } then: { close() }
        }
    }

    // MARK: Header

    /// Between the window's corners. The + stands where it stands over the page, so the finger finds it without looking.
    private var header: some View {
        VStack(spacing: 0) {
            CornerBar(spacing: Design.Space.xs) {
                if sizeClass != .compact { searchField } else { title; Spacer(minLength: 0) }
                menu
                Button(action: finish) {
                    Image(systemName: "checkmark").font(.body.weight(.bold)).foregroundStyle(Design.onAccent)
                        .frame(width: 36, height: 36).background(Design.accent, in: Circle())
                        .frame(width: Design.Size.touch, height: Design.Size.touch).contentShape(Rectangle()).contentShape(.hoverEffect, Circle()).hoverEffect(.lift)
                }
                .help("Done").accessibilityLabel("Done")
                .keyboardShortcut(.cancelAction).accessibilityIdentifier("overview.done")
                Button { added += 1; openNew() } label: { BrowserNewTabFace(turns: added) }
                    .accessibilityLabel(model.group(filter).map { "New tab in \($0.name)" } ?? "New tab").disabled(!model.hasRoom)
                    .accessibilityIdentifier("overview.add")
            }
            if sizeClass == .compact { searchField.padding(.horizontal, Design.Space.l).padding(.top, Design.Space.xs) }
        }
        .buttonStyle(.press)
    }

    private var title: some View {
        HStack(spacing: Design.Space.s) {
            SessionSign(mark: model.sessionMark, size: 20)
            Text(model.sessionName).font(Design.Typography.panel).lineLimit(1)
        }
        .accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
    }

    private var menu: some View {
        Menu {
            Button("Group Tabs by Website", systemImage: "rectangle.3.group") { Design.Motion.run { model.groupTabsByWebsite() } }
                .disabled(model.tabs.count < 2)
            Button("Close Duplicate Tabs", systemImage: "square.on.square.dashed") { Design.Motion.run { model.closeDuplicateTabs() } }
                .disabled(model.duplicateTabs.isEmpty)
            Button("Add Tabs to Reading List…", systemImage: "eyeglasses") { choosing = true }
                .disabled(!model.tabs.contains { model.pageURL($0.id) != nil }).accessibilityIdentifier("overview.addReading")
            if model.stripTabs.contains(where: { $0.id != model.selectedTab }) {
                Button("Close Other Tabs", systemImage: "rectangle.on.rectangle.slash", role: .destructive) { Design.Motion.run { model.closeTabs(named: model.selectedTab, scope: .others) } }
                Button("Close All Tabs", systemImage: "xmark.square", role: .destructive) { model.closeTabs(named: model.selectedTab, scope: .all) }
            }
        } label: { IconLabel(symbol: "ellipsis") }
            .accessibilityLabel("Tab overview actions")
    }

    private var searchField: some View {
        HStack(spacing: Design.Space.s) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField("Search tabs in “\(model.sessionName)” and other sessions", text: $query).focused($searching).submitLabel(.search)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .onSubmit { if cards.count == 1, let only = cards.first { open(only.id) } }
                .accessibilityLabel("Search tabs").accessibilityIdentifier("overview.search")
            if !query.isEmpty { IconButton("Clear Search", symbol: "xmark.circle.fill", tint: .secondary) { query = "" }.arrives(scale: 0.6) }
        }
        .padding(.leading, Design.Space.l)
        .frame(minHeight: Design.Size.touch)
        .cardSurface(radius: Design.Size.touch / 2)
        .motion(Design.Motion.quick, value: query.isEmpty)
        .frame(maxWidth: .infinity)
    }

    // MARK: Groups

    private func show(group: UUID?) { Design.Motion.run { filter = group } }

    private var groupBar: some View {
        let counts = model.tabs.reduce(into: [UUID: Int]()) { counts, tab in
            if let group = tab.group { counts[group, default: 0] += 1 }
        }
        return ScrollView(.horizontal) {
            HStack(spacing: Design.Space.s) {
                chip("All Tabs", tint: model.tint, count: model.tabs.count, selected: filter == nil) { show(group: nil) }
                ForEach(model.groups) { group in
                    chip(group.name, tint: group.tint.color, count: counts[group.id] ?? 0, selected: filter == group.id) { show(group: group.id) }
                        .contextMenu {
                            Button("Edit Group…", systemImage: "pencil") { draft = TabGroupDraft(editing: group, in: model) }
                            Button("Add to Reading List", systemImage: "eyeglasses") { model.addToReadingList(tabs: model.tabs.filter { $0.group == group.id }.map(\.id)) }
                            Button("Ungroup Tabs", systemImage: "folder.badge.minus") { Design.Motion.run { model.deleteGroup(group.id, closingTabs: false) } }
                            Button("Close Group’s Tabs", systemImage: "xmark", role: .destructive) { Design.Motion.run { model.deleteGroup(group.id, closingTabs: true) } }
                        }
                        .dropDestination(for: BrowserTabDrag.self) { items, _ in
                            guard items.count == 1, let item = items.first, model.ownsDrag(item), !item.fromAddress,
                                  let tab = model.tab(item.tab), !tab.isPinned else { return false }
                            Design.Motion.run { model.setGroup(group.id, for: item.tab) }
                            return true
                        }
                        .arrives(scale: 0.7)
                }
                Button { draft = TabGroupDraft(model) } label: {
                    Label("New Group", systemImage: "plus").font(.subheadline.weight(.semibold)).foregroundStyle(Design.accent)
                        .padding(.horizontal, Design.Space.l).frame(minHeight: Design.Size.touch)
                        .overlay { Capsule().strokeBorder(Design.accent.opacity(0.35), style: StrokeStyle(lineWidth: 1.5, dash: [6, 5])) }
                        .contentShape(Capsule())
                }
                .buttonStyle(.pressCard).disabled(model.groups.count >= BrowserTabGroup.maximum)
                .accessibilityIdentifier("overview.newGroup")
            }
            .padding(.horizontal, Design.Space.l).padding(.top, Design.Space.m).padding(.bottom, Design.Space.xs)
        }
        .scrollIndicators(.hidden)
        .motion(value: model.groups)
    }

    private func chip(_ title: String, tint: Color, count: Int, selected: Bool, action: @escaping () -> Void) -> some View {
        Button { if !selected { Haptics.select() }; action() } label: {
            HStack(spacing: 7) {
                StatusDot(tint: tint, size: selected ? 10 : 8)
                Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
                RollingText(count).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, Design.Space.l).frame(minWidth: 112, minHeight: Design.Size.touch)
            .background(selected ? tint.opacity(0.22) : Design.fill, in: Capsule())
            .overlay { Capsule().strokeBorder(tint.opacity(selected ? 0.7 : 0), lineWidth: 1.5) }
            .contentShape(Capsule())
        }
        .buttonStyle(.pressCard).hovers(radius: Design.Size.touch / 2)
        .motion(Design.Motion.quick, value: selected)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("overview.group")
    }

    // MARK: Cards

    private var grid: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: Design.Space.xl) {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: sizeClass == .compact ? 150 : 210, maximum: 340), spacing: Design.Space.l)], spacing: Design.Space.l) {
                        ForEach(cards) { tab in
                            TabCard(model: model, snapshots: snapshots, tab: tab, hidden: hero != nil && hero?.tab == tab.id, open: { open(tab.id) }, newGroup: { draft = TabGroupDraft(model, members: [tab.id]) })
                                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("browserDrag")) } action: { frames.cards[tab.id] = $0 }
                                .id(tab.id)
                                .arrives(scale: 0.8)
                        }
                        if query.isEmpty { newTabCard.arrives(scale: 0.8) }
                    }
                    let elsewhere = query.isEmpty ? [] : model.findTabs(query).filter { $0.session.id != model.selectedSession }
                    if !elsewhere.isEmpty { otherSessions(elsewhere).arrives(y: 16) }
                    if cards.isEmpty, elsewhere.isEmpty, windowTabs.isEmpty, !query.isEmpty { NoResults(query: query).arrives(scale: 0.96) }
                    let others = filter == nil ? windowTabs : []
                    if !others.isEmpty { otherWindows(others).arrives(y: 16) }
                    if query.isEmpty, filter == nil, !model.recentlyClosedTabs.isEmpty { recentlyClosed.arrives(y: 16) }
                }
                .padding(Design.Space.l)
                .motion(value: cards.map(\.id))
                .motion(value: model.recentlyClosedTabs.map(\.id))
            }
            .scrollDismissesKeyboard(.immediately)
            .task { await arrive(scroll) }
        }
    }

    /// The same card as a tab's, so it lines up with the others at every width.
    private var newTabCard: some View {
        let shape = RoundedRectangle.rounded()
        return Button(action: openNew) {
            CardShell(fill: Design.accent.opacity(0.08)) { Color.clear } picture: { Color.clear }
                .overlay {
                    VStack(spacing: Design.Space.s) {
                        Image(systemName: "plus").font(.title.weight(.medium))
                        Text("New Tab").font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(Design.accent)
                }
                .overlay { shape.strokeBorder(Design.accent.opacity(0.4), style: StrokeStyle(lineWidth: 1.5, dash: [6, 5])) }
                .contentShape(shape)
        }
        .buttonStyle(.pressCard).hovers(.lift, radius: Design.Radius.tile).accessibilityLabel("New tab")
        .disabled(!model.hasRoom)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("browserDrag")) } action: { frames.newTab = $0 }
        .accessibilityIdentifier("overview.newTab")
    }

    // MARK: Elsewhere and before

    /// Tabs of the other sessions that fit the search; opening one changes to its session.
    private func otherSessions(_ matches: [BrowserTabMatch]) -> some View {
        Card("In Other Sessions", symbol: "person.2.fill", tint: model.tint) {
            VStack(spacing: 0) {
                ForEach(matches.prefix(20)) { match in
                    Button { leave(from: nil, to: nil) { model.open(match) } } label: {
                        SiteRow(icons: model.icons, address: match.tab.address, title: match.tab.title) { FactChip(match.session.name, symbol: "person.fill", tint: model.tint) }
                    }
                    .buttonStyle(.pressCard).accessibilityIdentifier("overview.otherSession")
                }
            }
        }
        .frame(maxWidth: Design.Size.column)
    }

    /// Tabs open in other windows that fit the search. Each is in one window only, so choosing one moves it here.
    private var windowTabs: [BrowserTabElsewhere] {
        guard model.family.count > 1 else { return [] }
        let words = SearchWords(query)
        return model.tabsElsewhere.filter { words.isEmpty || words.match($0.tab.title, $0.tab.address) }
    }
    private func otherWindows(_ tabs: [BrowserTabElsewhere]) -> some View {
        Card("In Other Windows", symbol: "macwindow.on.rectangle", tint: model.tint) {
            VStack(spacing: 0) {
                ForEach(tabs.prefix(40)) { item in
                    Button { leave(from: nil, to: nil) { model.take(item.id) } } label: {
                        SiteRow(icons: model.icons, address: item.tab.address, title: item.tab.title) { FactChip("Move Here", symbol: "arrow.down.left.square", tint: model.tint) }
                    }
                    .buttonStyle(.pressCard).accessibilityLabel(item.tab.title + ", in another window").accessibilityHint("Moves the tab to this window")
                    .accessibilityIdentifier("overview.moveHere")
                }
            }
        }
        .frame(maxWidth: Design.Size.column)
    }

    private var recentlyClosed: some View {
        Card("Recently Closed", symbol: "arrow.uturn.backward", tint: model.tint) {
            VStack(spacing: 0) {
                ForEach(model.recentlyClosedTabs.prefix(8)) { closed in
                    Button { leave(from: nil, to: nil) { model.reopen(closed) } } label: {
                        SiteRow(icons: model.icons, address: closed.tab.address, title: closed.tab.title) { RowSign("arrow.uturn.backward") }
                    }
                    .buttonStyle(.pressCard).arrives(y: -10)
                }
            }
        }
        .frame(maxWidth: Design.Size.column)
    }
}
