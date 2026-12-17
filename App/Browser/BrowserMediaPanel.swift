import SwiftUI
import FileManagerCore

/// Media found on the page: streams (with every quality), files, and page media held in memory.
struct BrowserMediaPanel: View {
    @ObservedObject var model: BrowserModel
    var showDownloads: () -> Void

    private var groups: [(title: String, links: [MediaLink])] {
        let media = model.media
        let streams = media.filter { $0.kind.isManifest }
        let videos = media.filter { $0.kind == .video || $0.kind == .media || $0.kind == .blob }
        let audio = media.filter { $0.kind == .audio }
        return [("Streams", streams), ("Videos", videos), ("Audio", audio)].filter { !$0.1.isEmpty }
    }

    var body: some View {
        VStack(spacing: 0) {
            BrowserPanelHeader(title: "Detected Media") {
                Button(action: model.scanMedia) { BrowserIcon(symbol: "arrow.clockwise") }
                    .accessibilityLabel("Rescan").accessibilityIdentifier("browser.media.rescan")
                Button(action: showDownloads) { BrowserIcon(symbol: "arrow.down.circle") }
                    .accessibilityLabel("Downloads")
            }
            Divider()
            List {
                if PlayingVideoControls.shown(model, tab: model.selectedTab) { PlayingVideoControls(model: model, tab: model.selectedTab) }
                if let drm = model.protectedTabs[model.selectedTab] {
                    Section {
                        Label("This player uses \(drm) protection. Protected video can’t be saved; unprotected sources below still can.", systemImage: "lock.fill")
                            .font(.subheadline).foregroundStyle(.orange)
                    }
                }
                if let error = model.error {
                    Section { Label(error, systemImage: "exclamationmark.circle").font(.subheadline).foregroundStyle(.secondary) }
                }
                if model.currentPageURL != nil {
                    Section {
                        Button(action: model.detectMore) {
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Advanced Detection").font(.body.weight(.semibold)).foregroundStyle(.primary)
                                    Text("Looks deeper with yt-dlp: every quality, playlists, and picture galleries.").font(.caption).foregroundStyle(.secondary)
                                }
                            } icon: { Image(systemName: "sparkle.magnifyingglass").foregroundStyle(Design.accent) }
                            .frame(maxWidth: .infinity, minHeight: Design.Size.touch, alignment: .leading).contentShape(Rectangle())
                        }
                        .buttonStyle(.pressCard).accessibilityIdentifier("browser.media.advanced")
                    }
                }
                if model.media.isEmpty {
                    ContentUnavailableView("No media found yet", systemImage: "play.rectangle", description: Text(
                        model.hasPlayerStream
                        ? "This player builds the video in memory. Play it for a few seconds, then tap Rescan; most players reveal their stream once playback starts."
                        : "Start playback on the page, then tap Rescan. Videos inside embedded players are found too."
                    ))
                } else {
                    ForEach(groups, id: \.title) { group in
                        Section {
                            ForEach(group.links) { link in row(link) }
                        } header: {
                            HStack {
                                Text(group.title)
                                Spacer()
                                if group.title != "Streams", group.links.count > 1 {
                                    Button("Download All") {
                                        for link in group.links where link.kind != .blob { model.downloadMedia(link) }
                                        showDownloads()
                                    }.font(.subheadline).textCase(nil)
                                }
                            }
                        }
                    }
                }
                Section {
                    DownloadLinkEntry(model: model, afterSubmit: showDownloads)
                } footer: { Text("Paste the address of a page with a video, a file, or an HLS or DASH stream.") }
            }
            .listStyle(.insetGrouped)
            .motion(value: model.media.map(\.id))
            .scrollContentBackground(.hidden)
        }
    }

    private func row(_ link: MediaLink) -> some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: link.kind.icon)
                .font(.title3).foregroundStyle(Design.accent)
                .frame(width: 44, height: 44)
                .background(Design.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: Design.Radius.control))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(link.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                let size = link.kind.isManifest ? nil : link.size.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
                Text([link.kind.label, link.host, size].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 4)
            Button { model.downloadMedia(link); if !link.kind.isManifest || model.streamRequest == nil { showDownloads() } } label: {
                BrowserIcon(symbol: link.kind.isManifest ? "arrow.down.to.line.circle" : "arrow.down", accented: true)
                    .background(Design.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: Design.Radius.control))
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(link.kind.isManifest ? "Choose quality and download \(link.title)" : "Download \(link.title)")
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
                } label: { BrowserIcon(symbol: "ellipsis.circle") }
                    .buttonStyle(.borderless).accessibilityLabel("Options for \(link.title)")
            }
        }.padding(.vertical, 4)
    }
}

/// The page's media: muting it, and speed, skipping and repeating for the video that plays, also inside
/// embedded players. The only place for these; the page menu keeps only Mute Tab.
private struct PlayingVideoControls: View {
    @ObservedObject var model: BrowserModel
    let tab: UUID

    static func shown(_ model: BrowserModel, tab: UUID) -> Bool {
        model.playingTabs.contains(tab) || model.audibleTabs.contains(tab) || model.mutedTabs.contains(tab)
    }

    var body: some View {
        let playing = model.playingTabs.contains(tab), muted = model.mutedTabs.contains(tab)
        Section("Playing Now") {
            HStack(spacing: Design.Space.s) {
                if model.audibleTabs.contains(tab) || muted {
                    button(muted ? "Unmute Media" : "Mute Media", muted ? "speaker.slash.fill" : "speaker.wave.2.fill", on: muted) { model.toggleMute(tab) }
                        .accessibilityIdentifier("browser.media.mute")
                }
                if playing {
                    button("Back 10 Seconds", "gobackward.10") { model.controlVideo("skip", value: -10, tab: tab) }
                    button("Forward 10 Seconds", "goforward.10") { model.controlVideo("skip", value: 10, tab: tab) }
                    button("Repeat", "repeat", on: model.loopingTabs.contains(tab)) { model.toggleLoop(tab) }
                }
                Spacer(minLength: 0)
                if playing {
                    Menu { VideoSpeedPicker(model: model, tab: tab) } label: {
                        Label((model.pageSpeeds[tab] ?? 1).formatted() + "×", systemImage: "gauge.with.dots.needle.67percent")
                            .font(.subheadline.weight(.semibold)).monospacedDigit().frame(minHeight: Design.Size.touch).contentShape(Rectangle())
                    }
                    .accessibilityLabel("Video Speed").accessibilityIdentifier("browser.media.speed")
                }
            }
            .buttonStyle(.borderless)
        }
    }

    private func button(_ title: String, _ symbol: String, on: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) { BrowserIcon(symbol: symbol, accented: on) }.accessibilityLabel(title).accessibilityAddTraits(on ? .isSelected : [])
    }
}

struct VideoSpeedPicker: View {
    @ObservedObject var model: BrowserModel
    let tab: UUID
    var body: some View {
        Picker("Video Speed", selection: Binding(get: { model.pageSpeeds[tab] ?? 1 }, set: { model.setPageSpeed($0, tab: tab) })) {
            ForEach(BrowserModel.pageSpeedChoices, id: \.self) { Text($0 == 1 ? "Normal" : $0.formatted() + "×").tag($0) }
        }
        .pickerStyle(.inline)
    }
}

/// A field for pasting a download address.
struct DownloadLinkEntry: View {
    @ObservedObject var model: BrowserModel
    var afterSubmit: () -> Void = {}
    @State private var text = ""
    var body: some View {
        HStack {
            TextField("Paste a file or stream address", text: $text)
                .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                .submitLabel(.go).onSubmit(submit)
                .frame(minHeight: 48)
                .accessibilityIdentifier("browser.media.url")
            Button(action: submit) { BrowserIcon(symbol: "arrow.down", accented: true) }
                .accessibilityLabel("Download Link").buttonStyle(.borderless)
                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }
    private func submit() {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        model.downloadLink(text, mediaOnly: true)
        text = ""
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
