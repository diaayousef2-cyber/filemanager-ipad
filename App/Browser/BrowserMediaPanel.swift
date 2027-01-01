import SwiftUI
import FileManagerCore

/// Media found on the page: streams (with every quality), videos as files in the sizes the page offers, sound,
/// what only the page's player can load, and the videos the page links to.
struct BrowserMediaPanel: View {
    @ObservedObject var model: BrowserModel
    var close: () -> Void
    var showDownloads: () -> Void
    @State private var related: [PageVideoLink] = []
    private struct RelatedChoice: Identifiable {
        let id = UUID()
        let owner: BrowserDocumentStamp
        let page: URL
        let title: String
        let videos: [PageVideoLink]
    }
    @State private var relatedOwner: BrowserDocumentStamp?
    @State private var choosing: RelatedChoice?
    @State private var looked = 0

    private static let tint = Design.Topic.calm.color

    private var groups: [(title: String, links: [MediaLink])] {
        let media = model.media
        return [("Streams", media.filter { $0.kind.isManifest }), ("In Memory", media.filter { $0.kind == .blob }), ("Audio", media.filter { $0.kind == .audio })].filter { !$0.1.isEmpty }
    }
    private var videos: [PageVideoFiles] { PageVideoFiles.grouped(model.media.filter { $0.kind == .video || $0.kind == .media }.map(\.item)) }
    /// Nothing else shows where the video comes from.
    private var onlyPlayer: Bool { model.hasPlayerStream && !model.media.contains { $0.kind.isManifest } }

    /// What the page says about its video. Asked again a moment later: many pages fill it in late.
    private func read() async {
        let tab = model.selectedTab
        guard let owner = model.documentStamp(for: tab), let view = model.views[tab], model.currentPageURL != nil else { return }
        for pause in [0.0, 2.5] {
            if pause > 0 { do { try await Task.sleep(for: .seconds(pause)) } catch { return } }
            guard model.holds(owner, selected: true) else { return }
            let facts = await PageFacts.read(view), found = await PageFacts.related(view)
            guard !Task.isCancelled, model.holds(owner, selected: true) else { return }
            Design.Motion.run { model.page(tab).facts = facts; related = found; relatedOwner = owner }
        }
    }

    var body: some View {
        PanelSheet("Detected Media", size: .popover, close: .none, onClose: close) {
            CardList(tint: Self.tint) { content }
                .listStyle(.insetGrouped)
                .environment(\.topicTint, Self.tint)
                .motion(value: model.media.map(\.id))
                .toolbar {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        Button { looked += 1; model.scanMedia() } label: { Label("Rescan", systemImage: "arrow.clockwise").symbolEffect(.rotate, value: looked) }
                            .accessibilityIdentifier("browser.media.rescan")
                        Button("Downloads", systemImage: "arrow.down.circle", action: showDownloads)
                    }
                }
        }
        .task(id: model.documentStamp(for: model.selectedTab)) { related = []; relatedOwner = nil; choosing = nil; await read() }
        .sheet(item: $choosing) { choice in
            if let center = model.downloads, model.holds(choice.owner, selected: true) {
                PageVideosSheet(videos: choice.videos, title: choice.title, page: choice.page, owner: choice.owner, model: model, center: center, showDownloads: showDownloads)
            }
        }
    }

    @ViewBuilder private var content: some View {
        if PlayingVideoCard.shown(model, tab: model.selectedTab) {
            Section { PlayingVideoCard(model: model, tab: model.selectedTab) }.listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
        }
        notes
        if onlyPlayer { fromPlayer }
        if model.media.isEmpty, !onlyPlayer {
            EmptyState("No Media Found Yet", symbol: "play.rectangle", message: "Start playback on the page, then tap Rescan. Videos inside embedded players are found too.", tint: Self.tint)
                .listRowBackground(Color.clear).listRowSeparator(.hidden)
        } else { found }
        if related.count > 1 {
            Section {
                Button {
                    guard let owner = relatedOwner, model.holds(owner, selected: true), let page = model.currentPageURL else { return }
                    choosing = RelatedChoice(owner: owner, page: page, title: model.page(owner.tab).facts?.title ?? model.activeTab.title, videos: related)
                } label: {
                    RowLabel("Videos on This Page", detail: "Choose several and save them one after another", symbol: "rectangle.stack.fill", tint: Design.Topic.calm.color, value: related.count.formatted()).contentShape(Rectangle())
                }
                .accessibilityIdentifier("browser.media.related")
            }
        }
        if model.currentPageURL != nil { advanced }
        Section { DownloadLinkEntry(model: model, afterSubmit: showDownloads) } footer: { Text("Paste the address of a page with a video, a file, or an HLS or DASH stream. Several addresses at once open the list of links.") }
    }

    @ViewBuilder private var notes: some View {
        if let drm = model.protectedTabs[model.selectedTab] {
            Section { NoticeBanner("This player uses \(drm) protection", detail: "Protected video can’t be saved; unprotected sources below still can.", symbol: "lock.fill", tone: .warning) }
                .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
        }
        BrowserPanelError(model: model)
    }

    /// The other downloader, apart from this list: it looks with yt-dlp.
    private var advanced: some View {
        Section {
            Button(action: model.detectMore) {
                RowLabel("Advanced Detection", detail: "Looks deeper with yt-dlp: every quality, playlists, and picture galleries.", symbol: "sparkle.magnifyingglass", tint: Design.Topic.tools.color).contentShape(Rectangle())
            }
            .accessibilityIdentifier("browser.media.advanced")
        }
    }

    @ViewBuilder private var found: some View {
        let videos = videos
        if !videos.isEmpty {
            Section { ForEach(videos) { video in fileRow(video) } } header: {
                header("Videos", count: videos.count, all: videos.count > 1 ? { for video in videos { model.downloadFiles(video) }; showDownloads() } : nil)
            }
        }
        ForEach(groups, id: \.title) { group in
            Section { ForEach(group.links) { link in row(link) } } header: {
                header(group.title, count: group.links.count, all: group.title != "Streams" && group.links.count > 1 ? {
                    for link in group.links where link.kind != .blob { model.downloadMedia(link) }
                    showDownloads()
                } : nil)
            }
        }
    }
    private func header(_ title: String, count: Int, all: (() -> Void)?) -> some View {
        HStack(spacing: Design.Space.s) {
            Text(title)
            RollingText(count).foregroundStyle(.tertiary)
            Spacer(minLength: 0)
            if let all { Button("Download All", action: all).rowAction().textCase(nil) }
        }
    }

    private func asks(_ link: MediaLink) -> Bool { link.kind.isManifest && model.downloads?.settings.askQuality == true }

    /// The page is opened once more, out of sight, and its player hands over what it loads.
    private var fromPlayer: some View {
        let facts = model.page(model.selectedTab).facts
        return Section {
            HStack(spacing: Design.Space.m) {
                PagePicture(url: facts?.picture, page: model.currentPageURL, owner: model.documentStamp(for: model.selectedTab), model: model).frame(width: 96, height: 54).clipShape(.rounded(Design.Radius.small)).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Design.Space.xxs) {
                    Text(facts?.title ?? model.activeTab.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                    if let duration = facts?.duration { FactChip(Format.interval(duration), symbol: "clock", tint: Self.tint) }
                }
                Spacer(minLength: Design.Space.xs)
                SaveButton(title: "Save from the Player") { model.downloadFromPlayer(facts ?? PageFacts()); showDownloads() }
                    .accessibilityIdentifier("browser.media.player")
            }
        } header: { Text("From the Player") } footer: {
            Text("This player builds its video in memory. The app opens the page once more, without sound, and saves what the player loads, as fast as the network allows. Keep the app open meanwhile. The quality is the one the player picks; a quality you chose on the page is usually remembered.")
        }
    }

    /// One video in the sizes the page offers: a tap saves the size the settings ask for.
    private func fileRow(_ video: PageVideoFiles) -> some View {
        let file = video.pick(maximumHeight: model.downloads?.settings.quality.height), several = video.files.count > 1
        func text(_ file: PageMediaItem) -> String { [file.height.map { "\($0)p" }, file.size.map(Format.bytes)].compactMap { $0 }.joined(separator: " · ") }
        return MediaRow(title: file.title, detail: file.url.host ?? "", symbol: "play.rectangle.fill", tint: Self.tint, facts: [text(file), several ? "\(video.files.count) sizes" : ""]) {
            SaveButton(title: "Download \(file.title)") { model.downloadFiles(video); showDownloads() }.accessibilityIdentifier("browser.media.download")
            Menu {
                if several { Section("Size") { ForEach(video.files, id: \.url) { size in Button(text(size)) { model.downloadFiles(video, height: size.height); showDownloads() } } } }
                Button("Open in New Tab", systemImage: "plus.square.on.square") { model.openInNewTab(file.url, background: true) }
                if !model.privateLibrary { Button("Copy Link", systemImage: "link") { UIPasteboard.general.url = file.url } }
            } label: { IconLabel(symbol: "ellipsis") }.accessibilityLabel("Options for \(file.title)")
        }
    }

    private func row(_ link: MediaLink) -> some View {
        let size = link.kind.isManifest ? nil : link.size.map(Format.bytes)
        return MediaRow(title: link.title, detail: link.host, symbol: link.kind.icon, tint: link.kind == .audio ? Design.Topic.music.color : link.kind.isManifest ? Design.Topic.web.color : Self.tint,
                        facts: [link.kind.label, size ?? ""]) {
            SaveButton(title: asks(link) ? "Choose quality and download \(link.title)" : "Download \(link.title)", symbol: asks(link) ? "slider.horizontal.3" : "arrow.down") {
                model.downloadMedia(link)
                if !link.kind.isManifest || model.streamRequest == nil { showDownloads() }
            }
            .accessibilityIdentifier("browser.media.download")
            if link.kind != .blob {
                Menu {
                    if link.kind.isManifest {
                        Button("Download Best Quality", systemImage: "sparkles") { model.downloadMedia(link, ask: false); showDownloads() }
                        Button("Choose Quality…", systemImage: "slider.horizontal.3") { model.downloadMedia(link, ask: true) }
                        if link.kind == .hls { Button("Record Live", systemImage: "record.circle") { model.downloadMedia(link, recordLive: true, ask: true) } }
                        Divider()
                    }
                    Button("Open in New Tab", systemImage: "plus.square.on.square") { model.openInNewTab(link.url, background: true) }
                    if !model.privateLibrary { Button("Copy Link", systemImage: "link") { UIPasteboard.general.url = link.url } }
                } label: { IconLabel(symbol: "ellipsis") }.accessibilityLabel("Options for \(link.title)")
            }
        }
    }
}

/// Something found: its badge, name, host, and facts as chips.
private struct MediaRow<Controls: View>: View {
    let title: String
    let detail: String
    let symbol: String
    let tint: Color
    let facts: [String]
    @ViewBuilder let controls: Controls
    var body: some View {
        HStack(spacing: Design.Space.m) {
            SymbolTile(symbol: symbol, tint: tint, scale: 1.2)
            VStack(alignment: .leading, spacing: Design.Space.xs) {
                Text(title).font(.subheadline.weight(.semibold)).lineLimit(2)
                if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                let shown = facts.filter { !$0.isEmpty }
                if !shown.isEmpty { FlowLayout(spacing: 4) { ForEach(shown, id: \.self) { FactChip($0, tint: tint) } } }
            }
            Spacer(minLength: Design.Space.xs)
            HStack(spacing: 0) { controls }.buttonStyle(.press)
        }
        .padding(.vertical, Design.Space.xs)
    }
}

/// The one thing to do with it. A borderless style of its own: rows of a list would otherwise answer as a whole.
private struct SaveButton: View {
    let title: String
    var symbol = "arrow.down"
    let action: () -> Void
    @State private var taps = 0
    var body: some View {
        Button { taps += 1; Haptics.tap(); action() } label: {
            Image(systemName: symbol).font(.body.weight(.bold)).foregroundStyle(Design.onAccent)
                .symbolEffect(.bounce, value: taps)
                .frame(width: 34, height: 34).background(Design.accent, in: Circle())
                .frame(width: Design.Size.touch, height: Design.Size.touch).contentShape(Rectangle())
                .contentShape(.hoverEffect, Circle()).hoverEffect(.lift)
        }
        .buttonStyle(.press)
        .help(title).accessibilityLabel(title)
    }
}

/// The page's media, playing: its picture and moving sound, muting, speed, skipping and repeating, also inside
/// embedded players. The only place for these; the page menu keeps only Mute Tab.
private struct PlayingVideoCard: View {
    let model: BrowserModel
    let tab: UUID

    static func shown(_ model: BrowserModel, tab: UUID) -> Bool {
        let page = model.page(tab)
        return page.playing || page.audible || page.muted
    }

    var body: some View {
        let page = model.page(tab), tint = Design.Topic.calm.color
        VStack(alignment: .leading, spacing: Design.Space.s) {
            HStack(spacing: Design.Space.m) {
                PagePicture(url: page.facts?.picture, page: model.pageURL(tab), owner: model.documentStamp(for: tab), model: model).frame(width: 96, height: 54).clipShape(.rounded(Design.Radius.small)).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Design.Space.xs) {
                    Text(page.facts?.title ?? model.activeTab.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                    HStack(spacing: Design.Space.s) {
                        StatusDot(tint: tint, live: page.playing)
                        Text(page.playing ? "Playing Now" : page.muted ? "Muted" : "Sound on the page").font(.footnote.weight(.medium)).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                PlayingBars(active: page.playing && !page.muted, tint: tint)
            }
            HStack(spacing: Design.Space.xs) {
                if page.audible || page.muted {
                    SymbolToggle(page.muted ? "Unmute Media" : "Mute Media", on: "speaker.slash.fill", off: "speaker.wave.2.fill", isOn: Binding(get: { page.muted }, set: { _ in model.toggleMute(tab) }), tint: Design.warning)
                        .accessibilityIdentifier("browser.media.mute")
                }
                if page.playing {
                    IconButton("Back 10 Seconds", symbol: "gobackward.10") { model.controlVideo("skip", value: -10, tab: tab) }
                    IconButton("Forward 10 Seconds", symbol: "goforward.10") { model.controlVideo("skip", value: 10, tab: tab) }
                    SymbolToggle("Repeat", on: "repeat.circle.fill", off: "repeat", isOn: Binding(get: { page.looping }, set: { _ in model.toggleLoop(tab) }))
                    Spacer(minLength: 0)
                    Menu { VideoSpeedPicker(model: model, tab: tab) } label: {
                        FactChip((page.speed ?? 1).formatted() + "×", symbol: "gauge.with.dots.needle.67percent", tint: page.speed == nil || page.speed == 1 ? Design.Topic.calm.color : Design.accent, value: page.speed ?? 1)
                            .frame(minHeight: Design.Size.touch).contentShape(Rectangle())
                    }
                    .accessibilityLabel("Video Speed").accessibilityIdentifier("browser.media.speed")
                }
            }
        }
        .padding(Design.Space.l)
        .cardSurface(tint: tint)
        .motion(value: page.playing)
    }
}
/// A sound that moves while something plays.
private struct PlayingBars: View {
    let active: Bool
    let tint: Color
    var body: some View {
        Ambient(active: active, fps: 20) { time in
            HStack(spacing: 3) {
                ForEach(0..<5, id: \.self) { index in
                    let beat = active ? abs(sin(time * 2.6 + Double(index) * 1.1)) : 0.15
                    Capsule().fill(tint).frame(width: 4, height: 6 + 20 * beat)
                }
            }
            .frame(height: 28)
        }
        .accessibilityHidden(true)
    }
}

struct VideoSpeedPicker: View {
    let model: BrowserModel
    let tab: UUID
    var body: some View {
        Picker("Video Speed", selection: Binding(get: { model.page(tab).speed ?? 1 }, set: { model.setPageSpeed($0, tab: tab) })) {
            ForEach(BrowserModel.pageSpeedChoices, id: \.self) { Text($0 == 1 ? "Normal" : $0.formatted() + "×").tag($0) }
        }
        .pickerStyle(.inline)
    }
}

/// A field for pasting a download address. Several at once go to the sheet that lists them.
struct DownloadLinkEntry: View {
    let model: BrowserModel
    var afterSubmit: () -> Void = {}
    @State private var text = ""
    private var empty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var body: some View {
        HStack(spacing: Design.Space.s) {
            Image(systemName: "link").foregroundStyle(Design.accent).accessibilityHidden(true)
            TextField("Paste a file or stream address", text: $text)
                .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                .submitLabel(.go).onSubmit(submit)
                .frame(minHeight: 48)
                .accessibilityIdentifier("browser.media.url")
            if !empty { SaveButton(title: "Download Link", action: submit).arrives(scale: 0.5) }
        }
        .motion(Design.Motion.quick, value: empty)
    }
    private func submit() {
        let pasted = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pasted.isEmpty else { return }
        text = ""
        if model.downloads != nil, LinkBatch.links(in: pasted).links.count > 1 { model.stage.downloadLinkDraft = pasted; afterSubmit(); return }
        model.downloadLink(pasted, mediaOnly: true)
        if model.streamRequest == nil, model.detection == nil { afterSubmit() }
    }
}

extension BrowserMediaKind {
    var label: String {
        switch self {
        case .hls: "HLS stream"
        case .dash: "DASH stream"
        case .video: "Video"
        case .audio: "Audio"
        case .blob: "Page media"
        case .media, .other: "Media file"
        }
    }
    var icon: String {
        switch self {
        case .hls, .dash: "dot.radiowaves.left.and.right"
        case .audio: "waveform"
        case .video, .blob, .media, .other: "play.rectangle"
        }
    }
}
