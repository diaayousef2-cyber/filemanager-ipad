import SwiftUI
import WebKit
import FileManagerCore

/// A picture found on a page: the largest version it offers, and what the page shows now.
struct PageImage: Identifiable, Equatable {
    let url: URL
    let preview: URL
    let width: Int
    let height: Int
    var id: URL { url }
    var large: Bool { width >= 600 || height >= 600 || width == 0 }
}

enum PageImagesScript {
    /// Pictures of the page and its same-origin frames: the linked full-size file, else the biggest
    /// `srcset` entry, else the picture itself. Icons and spacers are left out.
    static let source = #"""
    const found = new Map();
    const web = (raw, base) => {
      if (!raw || raw.length > 8192) return;
      try { const url = new URL(raw, base); if (/^https?:$/.test(url.protocol) && !url.username && !url.password) return url.href; } catch (_) {}
    };
    const picture = /\.(?:jpe?g|png|webp|gif|avif|heic|bmp|tiff?)(?:[?#]|$)/i;
    const biggest = (set, base) => {
      let best, size = 0;
      for (const part of (set || '').split(/,\s+/).slice(0, 40)) {
        const [address, hint] = part.trim().split(/\s+/);
        const value = parseFloat(hint) || 1, url = web(address, base);
        if (url && value > size) { size = value; best = url; }
      }
      return best;
    };
    function add(url, preview, width, height) {
      if (!url || found.size >= 600) return;
      const known = found.get(url);
      if (!known || known.width < width) found.set(url, {url, preview: preview || url, width: Math.round(width) || 0, height: Math.round(height) || 0});
    }
    function scan(root, base, depth) {
      for (const img of root.querySelectorAll('img')) {
        const shown = web(img.currentSrc || img.src, base);
        const lazy = web(img.dataset.src || img.dataset.original || img.dataset.lazySrc, base);
        const w = img.naturalWidth, h = img.naturalHeight, box = img.getBoundingClientRect();
        if ((w && h ? Math.min(w, h) < 90 : Math.max(box.width, box.height) < 90) && !lazy) continue;
        const link = web(img.closest('a[href]')?.getAttribute('href'), base);
        const sources = [...(img.closest('picture')?.querySelectorAll('source') ?? [])].map(item => item.srcset).join(', ');
        const set = biggest([img.srcset, img.dataset.srcset, sources].filter(Boolean).join(', '), base);
        const full = link && picture.test(link) ? link : undefined;
        add(full || set || lazy || shown, shown || lazy || set, full ? 0 : w, full ? 0 : h);
      }
      for (const video of root.querySelectorAll('video[poster]')) add(web(video.poster, base), undefined, video.videoWidth, video.videoHeight);
      let looked = 0;
      for (const node of root.querySelectorAll('[style*="background"], a, div, span, section, figure, li')) {
        if (++looked > 4000) break;
        const value = getComputedStyle(node).backgroundImage;
        if (!value.startsWith('url(')) continue;
        const box = node.getBoundingClientRect();
        if (Math.min(box.width, box.height) < 120) continue;
        add(web(/^url\(["']?(.*?)["']?\)/.exec(value)?.[1], base), undefined, box.width, box.height);
      }
      if (depth < 2) for (const frame of root.querySelectorAll('iframe')) {
        try { if (frame.contentDocument) scan(frame.contentDocument, frame.contentDocument.baseURI, depth + 1); } catch (_) {}
      }
    }
    scan(document, document.baseURI, 0);
    return [...found.values()];
    """#
}

extension BrowserModel {
    /// The pictures on the focused tab's page.
    func pageImages(tab id: UUID? = nil) async -> [PageImage] {
        let tab = id ?? selectedTab
        let generation = documentGeneration[tab, default: 0]
        guard browsingAvailable, let view = views[tab], let page = view.url,
              let value = try? await view.callAsyncJavaScript(PageImagesScript.source, arguments: [:], in: nil, contentWorld: ReaderScript.world) as? [[String: Any]], !Task.isCancelled, browsingAvailable, views[tab] === view, documentGeneration[tab, default: 0] == generation, view.url == page else { return [] }
        return value.prefix(600).compactMap { item in
            guard let raw = item["url"] as? String, let url = URL(string: raw), Self.allowed(url) else { return nil }
            let preview = (item["preview"] as? String).flatMap(URL.init(string:)).flatMap { Self.allowed($0) ? $0 : nil } ?? url
            return PageImage(url: url, preview: preview, width: (item["width"] as? NSNumber)?.intValue ?? 0, height: (item["height"] as? NSNumber)?.intValue ?? 0)
        }
    }

    /// Saves pictures through the download center; public ones may go into a folder named after the page.
    func downloadImages(_ images: [PageImage], folder: Bool, source: UUID? = nil, page: URL? = nil) {
        let tab = source ?? selectedTab
        guard browsingAvailable, let downloads, let url = pageURL(tab), page == nil || page == url, let title = self.tab(tab)?.title else { return }
        var destination: DownloadDestination?
        if folder, !privateLibrary {
            let name = DownloadPolicy.filename(title.isEmpty ? url.host ?? "Images" : String(title.prefix(80)), mime: nil)
            let path = downloads.settings.publicFolder + "/" + name
            if (try? PathPolicy.validate(path)) != nil { destination = .publicFolder(path) }
        }
        for image in images {
            startDownload(image.url, page: url, tab: tab, webFallback: true, destination: destination)
        }
    }
}

/// Every picture of a page as a grid: tap to choose, then save them all at once.
struct PageImagesPanel: View {
    @ObservedObject var model: BrowserModel
    var close: () -> Void
    var showDownloads: () -> Void
    @State private var images: [PageImage]?
    @State private var chosen: Set<URL> = []
    @State private var largeOnly = true
    @State private var folder = true
    @State private var source: UUID?
    @State private var page: URL?
    @State private var generation: UInt64 = 0
    @StateObject private var previews = PageImagePreviews()

    private var current: Bool {
        guard let source, let page else { return false }
        return model.browsingAvailable && model.documentGeneration[source, default: 0] == generation && model.pageURL(source) == page
    }

    private var shown: [PageImage] { (images ?? []).filter { !largeOnly || $0.large } }

    var body: some View {
        NavigationStack {
            Group {
                if images == nil { ProgressView("Looking for images…").frame(maxWidth: .infinity, maxHeight: .infinity) }
                else if !current {
                    ContentUnavailableView("The page changed", systemImage: "arrow.trianglehead.clockwise", description: Text("Open Images on Page again to choose pictures from the current page."))
                } else if shown.isEmpty {
                    ContentUnavailableView("No images here", systemImage: "photo", description: Text(largeOnly && images?.isEmpty == false ? "Only small images were found. Turn off Large Only to see them." : "Scroll the page so its images load, then try again."))
                } else { grid }
            }
            .background(Design.canvas)
            .appNavigationTitle("Images on Page")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done", action: close) }
                ToolbarItemGroup(placement: .primaryAction) {
                    Menu("Options", systemImage: "line.3.horizontal.decrease.circle") {
                        Toggle("Large Only", isOn: $largeOnly)
                        if !model.privateLibrary { Toggle("Save into a Folder for This Page", isOn: $folder) }
                    }
                    Button(allChosen ? "Select None" : "Select All") { chosen = allChosen ? [] : Set(shown.map(\.url)) }.disabled(shown.isEmpty)
                }
            }
            .safeAreaInset(edge: .bottom) {
                if current, count > 0 {
                    Button {
                        guard let source, let page else { return }
                        model.downloadImages(shown.filter { chosen.contains($0.url) }, folder: folder, source: source, page: page)
                        showDownloads()
                    } label: {
                        Label(count == 1 ? "Save 1 Image" : "Save \(count) Images", systemImage: "square.and.arrow.down").font(.headline)
                            .contentTransition(.numericText(value: Double(count))).frame(maxWidth: 420, minHeight: 34)
                    }
                    .buttonStyle(.borderedProminent).tint(Design.accent)
                    .padding(Design.Space.m)
                    .accessibilityIdentifier("images.save")
                    .arrives(y: 40)
                }
            }
            .motion(Design.Motion.quick, value: chosen)
            .motion(value: largeOnly)
        }
        .task {
            source = model.selectedTab; page = model.currentPageURL; generation = model.documentGeneration[model.selectedTab, default: 0]
            images = await model.pageImages(tab: source)
        }
    }

    private var count: Int { shown.count { chosen.contains($0.url) } }
    private var allChosen: Bool { !shown.isEmpty && count == shown.count }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 10)], spacing: 10) {
                ForEach(shown) { image in
                    let selected = chosen.contains(image.url)
                    Button { if selected { chosen.remove(image.url) } else { chosen.insert(image.url) } } label: {
                        PageImageCell(model: model, image: image, source: source, page: page, generation: generation, previews: previews)
                            .overlay(alignment: .topTrailing) { SelectionMark(selected: selected).padding(7) }
                            .overlay { RoundedRectangle(cornerRadius: Design.Radius.tile).strokeBorder(Design.accent, lineWidth: selected ? 3 : 0) }
                            .scaleEffect(selected ? 0.95 : 1)
                    }
                    .buttonStyle(.pressCard)
                    .accessibilityLabel(image.url.lastPathComponent)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("images.item")
                    .arrives(scale: 0.85)
                }
            }
            .padding(Design.Space.l)
        }
    }
}

/// Only decoded thumbnails, scoped to this picker/document. A recycled grid cell never needs to
/// fetch and decode an image again while its preview fits. No original payload or disk cache.
@MainActor final class PageImagePreviews: ObservableObject {
    private let cache = NSCache<NSURL, UIImage>()
    init() { cache.countLimit = 96; cache.totalCostLimit = 12 * 1_048_576 }
    func image(_ url: URL) -> UIImage? { cache.object(forKey: url as NSURL) }
    func store(_ image: UIImage, for url: URL) {
        guard let cg = image.cgImage, cg.height <= 720, cg.bytesPerRow <= 4096 else { return }
        cache.setObject(image, forKey: url as NSURL, cost: cg.bytesPerRow * cg.height)
    }
}

private struct PageImageCell: View {
    let model: BrowserModel
    let image: PageImage
    let source: UUID?
    let page: URL?
    let generation: UInt64
    let previews: PageImagePreviews
    @State private var picture: UIImage?
    @State private var failed = false

    var body: some View {
        Design.panel.aspectRatio(1, contentMode: .fit)
            .overlay {
                if let picture { Image(uiImage: picture).resizable().scaledToFill().transition(.opacity) }
                else { Image(systemName: failed ? "photo.badge.exclamationmark" : "photo").font(.title2).foregroundStyle(.tertiary) }
            }
            .overlay(alignment: .bottomLeading) {
                if image.width > 0 {
                    Text("\(image.width) × \(image.height)").font(.caption2.weight(.semibold)).monospacedDigit()
                        .padding(.horizontal, 6).padding(.vertical, 3).background(.regularMaterial, in: Capsule()).padding(6)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: Design.Radius.tile))
            .contentShape(RoundedRectangle(cornerRadius: Design.Radius.tile))
            .motion(Design.Motion.fade, value: picture != nil)
            .task(id: image.preview) { @MainActor in
                guard let source, let page else { return }
                @MainActor
                func current() -> Bool { !Task.isCancelled && model.browsingAvailable && model.pageURL(source) == page &&
                    model.documentGeneration[source, default: 0] == generation }
                guard current() else { return }
                picture = previews.image(image.preview); failed = false
                guard picture == nil else { return }
                guard let data = try? await model.imageData(image.preview, tab: source, page: page, preview: true),
                      let small = await ThumbnailWorker.shared.image(data: data, dimension: 360) else { failed = !Task.isCancelled; return }
                guard current() else { return }
                previews.store(small, for: image.preview)
                picture = small
            }
    }
}
