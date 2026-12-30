import SwiftUI
import FileManagerCore

/// Choosing what to save from a stream: picture quality, audio languages, subtitles, name and folder.
/// how it is downloaded. What was chosen last is chosen at first; sizes are measured from a few parts of the stream,
/// and estimated from its bit rates until then.
struct StreamOptionsSheet: View {
    let request: StreamChoiceRequest
    let browser: BrowserModel
    let center: DownloadCenter
    var showDownloads: () -> Void
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var app: AppModel
    @State private var stream: InspectedStream?
    @State private var failure: String?
    @State private var video: String?
    @State private var audio: [String] = []
    @State private var subtitles: Set<String> = []
    @State private var name = ""
    @State private var destination: DownloadDestination?
    @State private var destinationName: String?
    @State private var choosing = false
    @State private var remember = false
    @State private var attempt = 0
    @State private var choices = DownloadChoices()
    /// Sizes measured so far, by picture and sound.
    @State private var measured: [String: Int64] = [:]

    var body: some View {
        PanelSheet(request.record ? "Record Live Stream" : "Download Video", size: .large, close: .cancel,
                   confirm: PanelAction(request.record ? "Record" : "Download", enabled: stream != nil && stream?.options.drm == nil && (video != nil || !audio.isEmpty), id: "streamOptions.download", action: start)) {
            Group {
                if let stream { options(stream.options).screenChange() }
                else if let failure { FailureState("Can’t Read This Stream", message: failure) { self.failure = nil; attempt += 1 } }
                else { LoadingState("Reading qualities…") }
            }
        }
        .sheet(isPresented: $choosing) {
            DestinationPicker(request: DestinationRequest(items: [], mode: .choose) { target in
                switch target {
                case .publicFolder(let path): destination = .publicFolder(path); destinationName = path.isEmpty ? "My Files" : (path as NSString).lastPathComponent
                case .vaultFolder(let id): destination = .vaultFolder(id); destinationName = nil; Task { destinationName = await center.vaultFolderName(id) }
                }
            }, model: app)
        }
        .task(id: attempt) { await load() }
        .task(id: stream == nil ? "" : key(video)) { await measure() }
    }

    private func key(_ video: String?) -> String { ([video ?? ""] + audio).joined(separator: "|") }
    private func measure() async {
        let key = key(video)
        guard let stream, measured[key] == nil else { return }
        do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        guard let bytes = await browser.measureStream(request, stream, selection: StreamSelection(video: video, audio: audio)), !Task.isCancelled else { return }
        measured[key] = bytes
    }
    /// Bit rates in playlists are often wrong, and all in the same way: one measured size corrects the others.
    private func size(_ options: StreamOptions, _ choice: String?) -> Int64? {
        if let known = measured[key(choice)] { return known }
        guard let estimate = options.estimatedBytes(StreamSelection(video: choice, audio: audio)) else { return nil }
        guard let known = measured[key(video)], let own = options.estimatedBytes(StreamSelection(video: video, audio: audio)), own > 0 else { return estimate }
        return Int64(min(Double(DownloadPolicy.maximum), Double(estimate) * Double(known) / Double(own)))
    }

    private func load() async {
        if name.isEmpty { name = DownloadCenter.streamName(request.title ?? request.url.deletingPathExtension().lastPathComponent) }
        if let prepared = request.prepared, attempt == 0 { choices = DownloadChoices(prepared) }
        if destination == nil, let original = request.prepared?.destination {
            destination = original
            switch original {
            case .publicFolder(let path): destinationName = path.isEmpty ? "My Files" : (path as NSString).lastPathComponent
            case .vaultFolder(let id): destinationName = await center.vaultFolderName(id)
            }
        }
        do {
            let found = try await browser.inspectStream(request)
            let preferred = found.extracted?.defaultSelection(maximumHeight: center.settings.quality.height)
                ?? found.options.defaultSelection(maximumHeight: center.settings.quality.height)
            video = preferred.video
            audio = preferred.audio
            switch center.settings.subtitles {
            case .all: subtitles = Set(found.extracted?.subtitles.filter { !$0.automatic }.map(\.id) ?? found.options.subtitles.map(\.id))
            case .none: subtitles = []
            case .preferred: subtitles = Set(preferred.subtitles)
            }
            Design.Motion.run(Design.Motion.fade) { stream = found }
        } catch is CancellationError { } catch { failure = FileJob.message(error) }
    }

    private func options(_ options: StreamOptions) -> some View {
        CardList {
            Section {
                TextField("Name", text: $name).font(.headline).accessibilityIdentifier("streamOptions.name")
                HStack {
                    if let duration = options.duration, duration > 0, !options.isLive { Label(Format.interval(duration), systemImage: "clock") }
                    if options.isLive { Label("Live", systemImage: "dot.radiowaves.left.and.right").foregroundStyle(Design.danger) }
                    Spacer()
                    if let bytes = size(options, video) { RollingText("About " + Format.bytes(bytes), value: Double(bytes)) }
                }.font(.subheadline).foregroundStyle(.secondary)
            } footer: {
                if options.isLive { Text("Recording continues until you stop it in Downloads, then saves everything recorded as one video.") }
            }
            if let drm = options.drm {
                NoticeBanner("This video is protected by \(drm).", detail: "Protected video can’t be saved.", symbol: "lock.fill", tone: .warning)
                    .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
            }
            if options.video.count > 1 || options.video.first?.height != nil {
                Section {
                    ForEach(options.video) { choice in
                        choiceRow(title: choice.title, detail: choice.detail, size: size(options, choice.id), selected: video == choice.id) { video = choice.id }
                    }
                    if !options.isLive { Toggle("Always This Quality, Without Asking", isOn: $remember).accessibilityIdentifier("streamOptions.remember") }
                } header: { Text("Quality") } footer: { if remember { Text("The next video starts at once with this quality or the nearest there is. Change it in Download Settings.") } }
            }
            if !options.audio.isEmpty {
                Section {
                    ForEach(options.audio) { choice in
                        choiceRow(title: choice.name + (language(choice.language).map { " (\($0))" } ?? ""), detail: choice.detail, size: nil, selected: audio.contains(choice.id)) {
                            if let index = audio.firstIndex(of: choice.id) { if audio.count > 1 { audio.remove(at: index) } } else { audio.append(choice.id) }
                        }
                    }
                } header: { Text("Sound") } footer: { if options.audio.count > 1 { Text("Choose more than one language to keep them all in the video; the first plays by itself.") } }
            }
            if !options.subtitles.isEmpty {
                Section("Subtitles") {
                    ForEach(options.subtitles) { choice in
                        choiceRow(title: choice.name + (choice.forced ? " (forced)" : ""), detail: language(choice.language) ?? "", size: nil, selected: subtitles.contains(choice.id)) {
                            if subtitles.contains(choice.id) { subtitles.remove(choice.id) } else { subtitles.insert(choice.id) }
                        }
                    }
                }
            }
            Section("Save To") {
                Button { choosing = true } label: {
                    RowLabel(destinationName ?? defaultFolder, symbol: app.inVault ? "lock.shield" : "folder", tint: Design.Topic.storage.color, value: "Change").contentShape(Rectangle())
                }
                .foregroundStyle(.primary).accessibilityIdentifier("streamOptions.destination")
            }
            DownloadChoicesSection(choices: $choices, usual: center.settings.connections, live: options.isLive)
        }
        .listStyle(.insetGrouped)
        .motion(value: remember)
    }

    private func language(_ code: String?) -> String? { code.map { Locale.current.localizedString(forLanguageCode: $0) ?? $0 } }
    private var defaultFolder: String {
        let base = app.inVault ? (center.vaultFolder?.name ?? "Downloads") : (center.settings.publicFolder as NSString).lastPathComponent
        return center.settings.organizeByKind ? base + " › Videos" : base
    }

    private func choiceRow(title: String, detail: String, size: Int64?, selected: Bool, action: @escaping () -> Void) -> some View {
        Button { Haptics.select(); Design.Motion.run(Design.Motion.quick, action) } label: {
            HStack(spacing: Design.Space.m) {
                SelectionMark(selected: selected)
                VStack(alignment: .leading, spacing: Design.Space.xxs) {
                    Text(title).font(.body.weight(.medium)).foregroundStyle(.primary)
                    if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 0)
                if let size { Text(Format.bytes(size)).font(.caption).monospacedDigit().foregroundStyle(.secondary) }
            }
            .frame(minHeight: Design.Size.touch).contentShape(Rectangle())
        }
        .buttonStyle(.pressCard)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private func start() {
        guard let stream else { return }
        var request = request
        if request.prepared == nil { request.url = stream.source }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { request.title = trimmed }
        let ordered = stream.options.subtitles.map(\.id).filter(subtitles.contains)
        guard browser.startStream(request, selection: StreamSelection(video: video, audio: audio, subtitles: ordered), destination: destination, choices: choices) else {
            failure = browser.error ?? "This download could not be added."; self.stream = nil; return
        }
        let choice = stream.options.video.first { $0.id == video }
        if let choice, !choice.audioOnly, !stream.options.isLive {
            // The next video starts with what was chosen here.
            let best = stream.options.video.first { !$0.audioOnly }?.id == choice.id
            center.change { $0.quality = best ? .best : .nearest(choice.height); if remember { $0.askQuality = false } }
        }
        Haptics.success()
        dismiss()
        showDownloads()
    }
}

extension BrowserDownloadQuality {
    /// The setting that stands for a picture of this height.
    static func nearest(_ height: Int?) -> Self {
        guard let height else { return .best }
        return height <= 480 ? .economy : height <= 720 ? .hd : height <= 1080 ? .fullHD : .best
    }
}
