import SwiftUI
import FileManagerCore

/// A page Advanced Detection looks at.
struct DetectionRequest: Identifiable, Equatable {
    let id = UUID()
    let url: URL
    let session: UUID
    let tab: UUID
    let userAgent: String?
    var title: String?
}

extension BrowserModel {
    /// Looks at the focused page with yt-dlp and gallery-dl.
    func detectMore() {
        guard let url = currentPageURL else { error = "Open a page first, then look for its videos."; return }
        detection = detectionRequest(url: url, title: activeTab.title)
    }

    /// An address without a file name that says otherwise is most likely a page with a video on it.
    static func looksLikePage(_ url: URL) -> Bool { ["", "html", "htm", "xhtml", "php", "asp", "aspx", "jsp", "cfm"].contains(url.pathExtension.lowercased()) }

    func detectionRequest(url: URL, title: String? = nil) -> DetectionRequest {
        DetectionRequest(url: url, session: selectedSession, tab: selectedTab, userAgent: userAgents[selectedTab], title: title)
    }

    func detectionIdentity(_ request: DetectionRequest) async throws -> MediaExtractor.Identity {
        guard browsingAvailable, sessions.contains(where: { $0.id == request.session }) else { throw FMError.locked }
        let captured = await cookies(for: request.session)
        guard browsingAvailable, sessions.contains(where: { $0.id == request.session }) else { throw FMError.locked }
        return MediaExtractor.Identity(cookies: captured, userAgent: request.userAgent)
    }

    /// Starts a found video at the preferred quality, or an entry whose page is read when its turn comes.
    @discardableResult
    func downloadFound(_ url: URL, title: String, video: ExtractedVideo? = nil, selection: StreamSelection? = nil, destination: DownloadDestination? = nil, session: UUID? = nil, userAgent: String? = nil, choices: DownloadChoices? = nil) -> Bool {
        guard browsingAvailable, let downloads else { error = "Downloads are not available."; return false }
        let profile = session ?? selectedSession
        guard sessions.contains(where: { $0.id == profile }) else { error = "The original browser session was closed."; return false }
        var request = DownloadRequest(url: url, page: url, session: profile, userAgent: session == nil ? userAgents[selectedTab] : userAgent, title: title, kind: .stream, mediaIntent: true,
                                                   destination: destination, selection: selection, record: video?.live == true, privately: privateLibrary, extracted: true, found: video)
        choices?.apply(to: &request)
        let id = downloads.enqueue(request)
        if id == nil, let notice = downloads.notice(privately: privateLibrary) { error = notice }
        return id != nil
    }

    func downloadPlaylist(_ entries: [ExtractedEntry], session: UUID, userAgent: String?) -> Int {
        guard browsingAvailable, let downloads, sessions.contains(where: { $0.id == session }) else {
            error = "The original browser session was closed."; return 0
        }
        let queued = downloads.enqueue(entries.map { entry in
            DownloadRequest(url: entry.page, page: entry.page, session: session, userAgent: userAgent,
                            title: entry.title, kind: .stream, mediaIntent: true, privately: privateLibrary, extracted: true)
        }).count
        if queued == 0, let notice = downloads.notice(privately: privateLibrary) { error = notice }
        return queued
    }

    @discardableResult
    func downloadGallery(_ files: [ExtractedGallery.File], title: String, page: URL, session: UUID, userAgent: String?) -> Int {
        guard browsingAvailable, let downloads else { error = "Downloads are not available."; return 0 }
        guard sessions.contains(where: { $0.id == session }) else { error = "The original browser session was closed."; return 0 }
        var destination: DownloadDestination?
        if !privateLibrary, files.count > 1 {
            let path = downloads.settings.publicFolder + "/" + DownloadPolicy.filename(String(title.prefix(80)), mime: nil)
            if (try? PathPolicy.existing(path)) != nil { destination = .publicFolder(path) }
        }
        // Together: thousands added one by one hold up the screen for seconds.
        let queued = downloads.enqueue(files.map { file in
            DownloadRequest(url: file.url, page: page, session: session, userAgent: userAgent, destination: destination,
                            nameHint: file.name, privately: privateLibrary, headers: file.headers.isEmpty ? nil : file.headers)
        }).count
        if let notice = downloads.notice(privately: privateLibrary) { error = notice }
        return queued
    }
}

/// What yt-dlp and gallery-dl find at an address: videos in every quality, the entries of a
/// playlist, and the pictures of a gallery. Runs when opened, stops when closed.
struct AdvancedDetectionView: View {
    let request: DetectionRequest
    let model: BrowserModel
    let center: DownloadCenter
    var showDownloads: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var page: ExtractedPage?
    @State private var gallery: ExtractedGallery?
    @State private var failure: MediaExtractor.Failure?
    @State private var step = "Starting…"
    @State private var looking = true
    @State private var attempt = 0
    @State private var updating = false
    @State private var chosen: Set<URL> = []
    @State private var pictures: Set<URL> = []
    @State private var choice: StreamChoiceRequest?
    @State private var submittedQuality = false

    private var found: Bool { page != nil || gallery?.files.isEmpty == false }

    var body: some View {
        PanelSheet("Advanced Detection", size: .large, close: .close, closeID: "detection.done") {
            List {
                if let page { videos(page); entries(page) }
                if let gallery, !gallery.files.isEmpty { pictures(gallery) }
                if looking {
                    Section { HStack(spacing: Design.Space.m) { ProgressRing(size: 24); Text(step).foregroundStyle(.secondary).lineLimit(2).contentTransition(.opacity) }.frame(minHeight: Design.Size.touch) }
                        .motion(Design.Motion.fade, value: step)
                        .accessibilityIdentifier("detection.progress")
                } else if !found { nothing }
            }
            .listStyle(.insetGrouped)
            .motion(value: found)
            .motion(value: looking)
            .sheet(item: $choice, onDismiss: {
                // The quality sheet dismisses itself after successful submission. Wait until it
                // is gone before closing its presenting detector; otherwise UIKit can drop the
                // subsequent Downloads popover while the two sheets are leaving together.
                guard submittedQuality else { return } // Cancel returns to these results.
                submittedQuality = false
                guard model.detection?.id == request.id else { return }
                finish()
            }) { stream in
                StreamOptionsSheet(request: stream, browser: model, center: center) { submittedQuality = true }
            }
        }
        .task(id: attempt) { await look() }
    }

    // MARK: Looking

    private func look() async {
        looking = true; failure = nil; page = nil; gallery = nil; chosen = []; pictures = []; step = "Starting…"
        let identity: MediaExtractor.Identity
        do { identity = try await model.detectionIdentity(request) }
        catch { failure = .init(errorDescription: error.localizedDescription); looking = false; return }
        let url = request.url, title = request.title, generation = attempt
        let note: MediaExtractor.Note = { text in
            Task { @MainActor in if generation == attempt, looking { step = DownloadCenter.step(text) } }
        }
        async let images = try? MediaExtractor.shared.gallery(url, as: identity, title: title)
        do {
            let foundPage = try await MediaExtractor.shared.page(url, as: identity, note: note)
            guard !Task.isCancelled, generation == attempt else { return }
            page = foundPage; chosen = Set(foundPage.entries.map(\.page))
        } catch is CancellationError { return }
        catch { guard !Task.isCancelled, generation == attempt else { return }; failure = error as? MediaExtractor.Failure ?? .init(errorDescription: error.localizedDescription) }
        guard !Task.isCancelled, generation == attempt else { return }
        if page == nil { step = "Looking for pictures…" }
        let foundGallery = await images
        guard !Task.isCancelled, generation == attempt else { return }
        gallery = foundGallery
        pictures = Set(gallery?.files.map(\.url) ?? [])
        looking = false
    }

    private func updateAndRetry() {
        updating = true
        Task {
            defer { updating = false }
            do { _ = try await MediaExtractor.shared.update(); attempt += 1 }
            catch { failure = .init(errorDescription: "The update failed: " + error.localizedDescription) }
        }
    }

    private func finish() { dismiss(); showDownloads() }

    @ViewBuilder private var nothing: some View {
        Section {
            EmptyState("Nothing found", symbol: failure?.needsSignIn == true ? "person.crop.circle.badge.exclamationmark" : "sparkle.magnifyingglass",
                       message: (failure?.errorDescription ?? "Nothing to download was found on this page.")
                           + (failure?.needsSignIn == true ? "\nSign in to the site in this browser, then try again. Your sign-in is used for the download." : ""))
        }
        .listRowBackground(Color.clear)
        Section {
            Button("Try Again", systemImage: "arrow.clockwise") { attempt += 1 }.frame(minHeight: Design.Size.touch)
            Button(action: updateAndRetry) {
                HStack { Label("Update Detection and Try Again", systemImage: "arrow.down.circle"); if updating { Spacer(); ProgressRing(size: 22) } }
            }
            .frame(minHeight: Design.Size.touch).disabled(updating)
        } footer: { Text("Sites change often. An update fetches the newest yt-dlp and gallery-dl.") }
    }

    // MARK: Results

    @ViewBuilder private func videos(_ page: ExtractedPage) -> some View {
        if !page.videos.isEmpty {
            Section(page.videos.count == 1 ? "Video" : "Videos") {
                ForEach(page.videos) { video in
                    Button { choose(video) } label: {
                        row(title: video.title, detail: detail(video), thumbnail: video.thumbnail, trailing: "chevron.right")
                    }
                    .buttonStyle(.pressCard)
                    .accessibilityIdentifier("detection.video")
                }
            }
        }
    }

    private func choose(_ video: ExtractedVideo) {
        let address = page?.videos.count == 1 ? request.url : video.page ?? request.url
        guard center.settings.askQuality else {
            if model.downloadFound(address, title: video.title, video: video, session: request.session, userAgent: request.userAgent) { finish() }
            return
        }
        choice = StreamChoiceRequest(url: address, page: address, title: video.title, session: request.session, userAgent: request.userAgent, record: video.live, extracted: video)
    }

    private func detail(_ video: ExtractedVideo) -> String {
        let best = video.options(source: request.url).video.first
        return [video.author, video.duration.map { TimeText.format($0) }, best.map { "up to " + $0.title }, video.site].compactMap { $0 }.filter { !$0.isEmpty && $0 != "up to Audio only" }.joined(separator: " · ")
    }

    @ViewBuilder private func entries(_ page: ExtractedPage) -> some View {
        if !page.entries.isEmpty {
            Section {
                Button(chosen.isEmpty ? "Choose videos below" : "Download \(chosen.count) \(chosen.count == 1 ? "Video" : "Videos")", systemImage: "arrow.down.circle.fill") {
                    let queued = model.downloadPlaylist(page.entries.filter { chosen.contains($0.page) }, session: request.session, userAgent: request.userAgent)
                    if queued > 0 { finish() }
                }
                .font(.headline).frame(minHeight: Design.Size.touch).disabled(chosen.isEmpty).accessibilityIdentifier("detection.entries.download")
                ForEach(page.entries) { entry in
                    let selected = chosen.contains(entry.page)
                    Button { if selected { chosen.remove(entry.page) } else { chosen.insert(entry.page) } } label: {
                        row(title: entry.title, detail: entry.duration.map { TimeText.format($0) } ?? "", thumbnail: entry.thumbnail, selected: selected)
                    }
                    .buttonStyle(.pressCard).accessibilityAddTraits(selected ? .isSelected : [])
                }
            } header: {
                header(page.title.isEmpty ? "Playlist" : page.title, count: page.entries.count, all: chosen.count == page.entries.count) {
                    chosen = chosen.count == page.entries.count ? [] : Set(page.entries.map(\.page))
                }
            } footer: { Text("Each video is saved at your preferred quality: \(center.settings.quality.rawValue.lowercased()).") }
        }
    }

    private func pictures(_ gallery: ExtractedGallery) -> some View {
        Section {
            Button(pictures.isEmpty ? "Choose pictures below" : "Download \(pictures.count) \(pictures.count == 1 ? "File" : "Files")", systemImage: "arrow.down.circle.fill") {
                if model.downloadGallery(gallery.files.filter { pictures.contains($0.url) }, title: gallery.title.isEmpty ? request.title ?? "Pictures" : gallery.title, page: request.url, session: request.session, userAgent: request.userAgent) > 0 { finish() }
            }
            .font(.headline).frame(minHeight: Design.Size.touch).disabled(pictures.isEmpty).accessibilityIdentifier("detection.pictures.download")
            ForEach(gallery.files) { file in
                let selected = pictures.contains(file.url)
                Button { if selected { pictures.remove(file.url) } else { pictures.insert(file.url) } } label: {
                    HStack(spacing: Design.Space.m) {
                        SelectionMark(selected: selected)
                        Image(systemName: FileKind(extension: (file.name as NSString).pathExtension).symbol).foregroundStyle(.secondary)
                        Text(file.name).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 0)
                    }.frame(minHeight: Design.Size.touch).contentShape(Rectangle())
                }
                .buttonStyle(.pressCard).accessibilityAddTraits(selected ? .isSelected : [])
            }
        } header: {
            header("Pictures", count: gallery.files.count, all: pictures.count == gallery.files.count) {
                pictures = pictures.count == gallery.files.count ? [] : Set(gallery.files.map(\.url))
            }
        } footer: { if gallery.files.count > 1, !model.privateLibrary { Text("They are saved together in a folder named after the gallery.") } }
    }

    private func header(_ title: String, count: Int, all: Bool, toggle: @escaping () -> Void) -> some View {
        HStack {
            Text("\(title) · \(count)").lineLimit(1)
            Spacer()
            Button(all ? "Select None" : "Select All", action: toggle).font(.subheadline).textCase(nil)
        }
    }

    private func row(title: String, detail: String, thumbnail: URL?, trailing: String? = nil, selected: Bool? = nil) -> some View {
        HStack(spacing: Design.Space.m) {
            if let selected { SelectionMark(selected: selected) }
            DetectionThumbnail(model: model, url: thumbnail, page: request.url, tab: request.tab)
                .frame(width: 96, height: 54).background(Design.accent.opacity(0.10)).clipShape(.rounded(Design.Radius.small)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.subheadline.weight(.semibold)).lineLimit(2)
                if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer(minLength: 0)
            if let trailing { Image(systemName: trailing).font(.caption.weight(.semibold)).foregroundStyle(.tertiary) }
        }
        .frame(minHeight: 58).contentShape(Rectangle())
    }
}

/// A small picture kept in memory only, fetched the way the page would.
private struct DetectionThumbnail: View {
    let model: BrowserModel
    let url: URL?
    let page: URL
    let tab: UUID
    @State private var picture: UIImage?

    var body: some View {
        Color.clear.overlay {
            if let picture { Image(uiImage: picture).resizable().scaledToFill() } else { Image(systemName: "play.rectangle").foregroundStyle(.secondary) }
        }
        .task(id: url) {
            picture = nil
            guard let url, let data = try? await model.imageData(url, tab: tab, page: page), !Task.isCancelled else { return }
            let decoded = await ThumbnailWorker.shared.image(data: data, dimension: 240)
            if !Task.isCancelled { picture = decoded }
        }
    }
}
