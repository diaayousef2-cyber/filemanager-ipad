import SwiftUI
import FileManagerCore

/// A new tab: the websites last visited drifting around the session's sign, search, tiles for bookmarks, history and
/// downloads, recently closed tabs and recent pages. Runs up under the bars, so their glass has something to show.
struct BrowserStartPage: View {
    @ObservedObject var model: BrowserModel
    let tab: UUID
    /// Room the bars take.
    var topInset: CGFloat = 0
    /// Only a picture of itself (a swipe between tabs): nothing drifts.
    var still = false
    var focusAddress: () -> Void
    var present: (BrowserPanel) -> Void
    @State private var width: CGFloat = 0

    var body: some View {
        let recent = model.incognito ? [] : model.history.search("", session: model.selectedSession, limit: 24)
        ScrollView {
            VStack(alignment: .leading, spacing: Design.Space.xl) {
                hero(sites: Self.sites(recent))
                tiles.entrance(1)
                lists(recent: Array(recent.prefix(5)))
            }
            .frame(maxWidth: 880)
            .padding(.horizontal, Design.Space.l).padding(.top, topInset + Design.Space.xl).padding(.bottom, Design.Space.xxl)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .pageBackground(model.tint)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("browser.startPage")
    }

    /// One of each website, the latest first.
    private static func sites(_ entries: [HistoryEntry]) -> [HistoryEntry] {
        var seen = Set<String>()
        return Array(entries.filter { seen.insert(BrowserModel.host($0.address)).inserted }.prefix(7))
    }

    // MARK: Greeting and search

    private func hero(sites: [HistoryEntry]) -> some View {
        let orbit = SiteOrbit(icons: model.icons, sites: sites, tint: model.tint, symbol: model.incognito ? "eye.slash.fill" : "globe", still: still)
        // One view in two arrangements: turning the iPad does not start the picture again.
        let wide = width >= 640, layout = wide ? AnyLayout(HStackLayout(spacing: Design.Space.xl)) : AnyLayout(VStackLayout(spacing: Design.Space.m))
        return layout { orbit; greeting(centred: !wide) }
            .opacity(width > 0 ? 1 : 0)
    }

    private func greeting(centred: Bool) -> some View {
        VStack(alignment: centred ? .center : .leading, spacing: Design.Space.m) {
            Text(model.incognito ? "Incognito" : "New Tab").font(.system(.largeTitle, design: .rounded, weight: .bold)).accessibilityAddTraits(.isHeader)
            if model.incognito {
                Text("Tabs, history and site data are forgotten when you end Incognito. Files you save stay in Downloads.")
                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(centred ? .center : .leading)
            }
            search
            if !model.preferences.shortcuts.isEmpty { shortcuts }
        }
        .frame(maxWidth: .infinity, alignment: centred ? .center : .leading)
    }

    private var search: some View {
        Button(action: focusAddress) {
            HStack(spacing: Design.Space.m) {
                Image(systemName: "magnifyingglass").font(.title3.weight(.semibold)).foregroundStyle(.secondary).accessibilityHidden(true)
                ViewThatFits(in: .horizontal) {
                    Text("Search with \(model.preferences.searchEngine.rawValue) or enter an address")
                    Text("Search or enter address")
                }
                .font(.body.weight(.medium)).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 0)
                KeyHint("l")
            }
            .padding(.horizontal, Design.Space.l).frame(minHeight: Design.Size.primary)
            .cardSurface(radius: Design.Size.primary / 2)
            .elevation(.raised)
        }
        .buttonStyle(.pressCard).hovers(.lift, radius: Design.Size.primary / 2)
        .accessibilityIdentifier("browser.startSearch")
    }

    /// `yt cats`: the words that lead to a website's own search.
    private var shortcuts: some View {
        FlowLayout(spacing: 6) {
            ForEach(model.preferences.shortcuts.prefix(5)) { item in
                Button { model.addressStart = item.keyword + " "; focusAddress() } label: {
                    FactChip(item.keyword + " → " + item.name, tint: Design.Topic.calm.color).frame(minHeight: Design.Size.touch).contentShape(Rectangle())
                }
                .buttonStyle(.press).hoverEffect(.highlight)
                .accessibilityLabel("Search " + item.name)
            }
        }
    }

    // MARK: Tiles

    private var tiles: some View {
        FilledGrid(minimum: 170) {
            let saved = model.bookmarks.items.count { !$0.isFolder }
            tile("Bookmarks", symbol: "book.fill", tint: Design.Topic.documents.color, fact: saved > 0 ? saved.formatted() : nil) { present(.bookmarks) }
            StartReadingTile(reading: model.reading) { present(.reading) }
            if !model.incognito { tile("History", symbol: "clock.fill", tint: Design.Topic.tools.color.mix(with: Design.Topic.music.color, by: 0.6), fact: nil) { present(.history) } }
            StartDownloadsTile(model: model) { present(.downloads) }
        }
    }
    private func tile(_ title: String, symbol: String, tint: Color, fact: String?, action: @escaping () -> Void) -> some View {
        Button(action: action) { TopicTile(title: title, symbol: symbol, tint: tint, fact: fact) }
            .buttonStyle(.pressCard).hovers(.lift, radius: Design.Radius.card)
    }

    // MARK: Lists

    @ViewBuilder private func lists(recent: [HistoryEntry]) -> some View {
        let closed = Array(model.recentlyClosedTabs.prefix(4))
        if !closed.isEmpty || !recent.isEmpty {
            FilledGrid(minimum: 320) {
                if !closed.isEmpty {
                    Card("Recently Closed", symbol: "arrow.uturn.backward", tint: model.tint) {
                        VStack(spacing: 0) {
                            ForEach(closed) { item in row(item.tab.title, address: item.tab.address, sign: "arrow.uturn.backward") { model.reopen(item) } }
                        }
                    }
                }
                if !recent.isEmpty {
                    Card("Recently Visited", symbol: "clock", tint: model.tint) {
                        VStack(spacing: 0) {
                            ForEach(recent) { entry in
                                row(entry.title, address: entry.address, sign: "arrow.up.right") { if let url = URL(string: entry.address) { model.loadPage(url, in: tab) } }
                            }
                        }
                    }
                }
            }
            .entrance(2)
        }
    }
    private func row(_ title: String, address: String, sign: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { SiteRow(icons: model.icons, address: address, title: title) { RowSign(sign) } }
            .buttonStyle(.pressCard).hovers()
    }
}

/// The reading list, with what is still to be read.
private struct StartReadingTile: View {
    let reading: ReadingList
    let action: () -> Void
    var body: some View {
        let unread = reading.shelf.unread
        Button(action: action) {
            TopicTile(title: "Reading List", symbol: "eyeglasses", tint: Design.Topic.text.color, fact: unread > 0 ? "\(unread) unread" : nil)
                .shimmer(!reading.progress.isEmpty)
        }
        .buttonStyle(.pressCard).hovers(.lift, radius: Design.Radius.card)
        .accessibilityIdentifier("browser.startReading")
        .task { await reading.prepare() }
    }
}

/// The downloads, alive while something is on its way.
private struct StartDownloadsTile: View {
    let model: BrowserModel
    let action: () -> Void
    var body: some View {
        let summary = model.downloads?.summary
        Button(action: action) {
            TopicTile(title: "Downloads", symbol: "arrow.down.circle.fill", tint: Design.Topic.downloads.color, fact: summary.flatMap { $0.count > 0 ? "\($0.count) active" : nil })
                .shimmer((summary?.running ?? 0) > 0)
        }
        .buttonStyle(.pressCard).hovers(.lift, radius: Design.Radius.card)
    }
}

/// The websites last visited on two orbits around the browser's sign. They drift as the page opens and come to rest by
/// themselves: an open page does no work.
private struct SiteOrbit: View {
    @ObservedObject var icons: SiteIconCache
    let sites: [HistoryEntry]
    let tint: Color
    let symbol: String
    let still: Bool
    @State private var turned = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Circle().fill(RadialGradient(colors: [tint.opacity(0.22), tint.opacity(0)], center: .center, startRadius: 0, endRadius: 130))
            Circle().strokeBorder(tint.opacity(0.30), style: StrokeStyle(lineWidth: 1, dash: [3, 6])).frame(width: 140, height: 140)
                .rotationEffect(.degrees(turned ? 40 : 0))
            Circle().strokeBorder(tint.opacity(0.20), style: StrokeStyle(lineWidth: 1, dash: [3, 8])).frame(width: 214, height: 214)
                .rotationEffect(.degrees(turned ? -28 : 0))
            ForEach(Array(sites.enumerated()), id: \.element.id) { index, site in planet(index, site) }
            if sites.isEmpty { ForEach(0..<4, id: \.self) { index in moon(index) } }
            SymbolTile(symbol: symbol, tint: tint, filled: true, scale: 2.1).elevation(.floating)
        }
        .frame(width: 250, height: 240)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .accessibilityHidden(true).allowsHitTesting(false)
        .onAppear {
            guard !still, !reduceMotion, !EndlessMotion.still else { return }
            withAnimation(Design.Motion.drift) { turned = true }
        }
    }
    /// Every other one on the inner orbit; the two turn against each other and the icons stay upright.
    private func place(_ index: Int, of count: Int) -> (radius: CGFloat, angle: Double) {
        let inner = index % 2 == 0, start = Double(index) / Double(max(1, count)) * 360 - 70
        return (inner ? 70 : 107, start + (turned ? (inner ? 62 : -44) : 0))
    }
    private func planet(_ index: Int, _ site: HistoryEntry) -> some View {
        let (radius, angle) = place(index, of: sites.count)
        return SiteIcon(icons: icons, address: site.address, title: site.title, size: 22)
            .frame(width: 36, height: 36).background(Design.panel, in: Circle()).overlay { Circle().strokeBorder(Design.border, lineWidth: 0.75) }
            .elevation(.raised)
            .rotationEffect(.degrees(-angle)).offset(x: radius).rotationEffect(.degrees(angle))
    }
    private func moon(_ index: Int) -> some View {
        let (radius, angle) = place(index, of: 4)
        return Circle().fill(tint.opacity(0.55)).frame(width: index % 2 == 0 ? 12 : 9, height: index % 2 == 0 ? 12 : 9).offset(x: radius).rotationEffect(.degrees(angle))
    }
}
