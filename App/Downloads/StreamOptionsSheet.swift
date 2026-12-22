import SwiftUI
import FileManagerCore

/// Choosing what to save from a stream: picture quality, audio languages, subtitles, name and folder.
/// The best quality is chosen at first; sizes are estimated from the stream's bit rates.
struct StreamOptionsSheet: View {
    let request: StreamChoiceRequest
    @ObservedObject var browser: BrowserModel
    @ObservedObject var center: DownloadCenter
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

    var body: some View {
        NavigationStack {
            Group {
                if let stream { options(stream.options) }
                else if let failure {
                    ContentUnavailableView {
                        Label("Can’t read this stream", systemImage: "exclamationmark.triangle")
                    } description: { Text(failure) } actions: {
                        Button("Try Again") { self.failure = nil; Task { await load() } }.buttonStyle(.borderedProminent)
                    }
                } else {
                    VStack(spacing: Design.Space.m) {
                        ProgressView()
                        Text("Reading qualities…").foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .appNavigationTitle(request.record ? "Record Live Stream" : "Download Video")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(request.record ? "Record" : "Download", action: start).fontWeight(.semibold)
                        .disabled(stream == nil || stream?.options.drm != nil || (video == nil && audio.isEmpty))
                        .accessibilityIdentifier("streamOptions.download")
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
        }
        .task { await load() }
    }

    private func load() async {
        name = DownloadCenter.streamName(request.title ?? request.url.deletingPathExtension().lastPathComponent)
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
            stream = found
        } catch { failure = FileJob.message(error) }
    }

    @ViewBuilder private func options(_ options: StreamOptions) -> some View {
        List {
            Section {
                TextField("Name", text: $name).font(.headline).accessibilityIdentifier("streamOptions.name")
                HStack {
                    if let duration = options.duration, duration > 0, !options.isLive {
                        Label(Duration.seconds(duration).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2)), systemImage: "clock")
                    }
                    if options.isLive { Label("Live", systemImage: "dot.radiowaves.left.and.right").foregroundStyle(.red) }
                    Spacer()
                    if let bytes = options.estimatedBytes(StreamSelection(video: video, audio: audio)) {
                        Text("About " + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)).monospacedDigit()
                    }
                }.font(.subheadline).foregroundStyle(.secondary)
            } footer: {
                if options.isLive { Text("Recording continues until you stop it in Downloads, then saves everything recorded as one video.") }
            }
            if let drm = options.drm {
                Section {
                    Label("This video is protected by \(drm). Protected video can’t be saved.", systemImage: "lock.fill").foregroundStyle(.orange)
                }
            }
            if options.video.count > 1 || options.video.first?.height != nil {
                Section("Quality") {
                    ForEach(options.video) { choice in
                        choiceRow(title: choice.title, detail: choice.detail, size: options.estimatedBytes(StreamSelection(video: choice.id, audio: audio)), selected: video == choice.id) {
                            video = choice.id
                        }
                    }
                }
            }
            if !options.audio.isEmpty {
                Section {
                    ForEach(options.audio) { choice in
                        choiceRow(title: choice.name + (choice.language.map { " (\(Locale.current.localizedString(forLanguageCode: $0) ?? $0))" } ?? ""),
                                  detail: choice.detail, size: nil, selected: audio.contains(choice.id)) {
                            if let index = audio.firstIndex(of: choice.id) { if audio.count > 1 { audio.remove(at: index) } }
                            else { audio.append(choice.id) }
                        }
                    }
                } header: { Text("Audio") } footer: {
                    Text("Choose more than one language to keep them all in the video; the first is played by default.")
                }
            }
            if !options.subtitles.isEmpty {
                Section("Subtitles") {
                    ForEach(options.subtitles) { choice in
                        choiceRow(title: choice.name + (choice.forced ? " (forced)" : ""), detail: choice.language.flatMap { Locale.current.localizedString(forLanguageCode: $0) } ?? "",
                                  size: nil, selected: subtitles.contains(choice.id)) {
                            if subtitles.contains(choice.id) { subtitles.remove(choice.id) } else { subtitles.insert(choice.id) }
                        }
                    }
                }
            }
            Section("Save To") {
                Button { choosing = true } label: {
                    HStack {
                        Label(destinationName ?? defaultFolder, systemImage: center.vaultOpen ? "lock.shield" : "folder")
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                    }.frame(minHeight: Design.Size.touch)
                }
                .accessibilityIdentifier("streamOptions.destination")
            }
        }
        .listStyle(.insetGrouped)
    }

    private var defaultFolder: String {
        let base = center.vaultOpen ? (center.vaultFolder?.name ?? "Downloads") : (center.settings.publicFolder as NSString).lastPathComponent
        return center.settings.organizeByKind ? base + " › Videos" : base
    }

    private func choiceRow(title: String, detail: String, size: Int64?, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: Design.Space.m) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle").font(.title3)
                    .foregroundStyle(selected ? Design.accent : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.body.weight(.medium)).foregroundStyle(.primary)
                    if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 0)
                if let size { Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)).font(.caption).monospacedDigit().foregroundStyle(.secondary) }
            }
            .frame(minHeight: Design.Size.touch).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private func start() {
        guard let stream else { return }
        var request = request
        request.url = stream.source
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { request.title = trimmed }
        let ordered = stream.options.subtitles.map(\.id).filter(subtitles.contains)
        browser.startStream(request, selection: StreamSelection(video: video, audio: audio, subtitles: ordered), destination: destination)
        dismiss()
        showDownloads()
    }
}
