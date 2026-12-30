import SwiftUI
import FileManagerCore

/// Every picture of a page as a grid: tap to choose, then save them all at once.
struct PageImagesPanel: View {
    @ObservedObject var model: BrowserModel
    var close: () -> Void
    var showDownloads: () -> Void
    @State private var images: [PageImage]?
    @State private var chosen: Set<URL> = []
    @State private var largeOnly = true
    @State private var folder = true
    @State private var owner: BrowserDocumentStamp?
    @State private var saveIssue: String?
    @StateObject private var previews = PageImagePreviews()

    private var current: Bool {
        guard let owner, let page = owner.address, BrowserModel.allowed(page) else { return false }
        return model.holds(owner, selected: true)
    }

    private var shown: [PageImage] { (images ?? []).filter { !largeOnly || $0.large } }

    var body: some View {
        PanelSheet("Images on Page", size: .page, close: .close, onClose: close) {
            ZStack {
                if images == nil { LoadingState("Looking for images…") }
                else if !current { EmptyState("The Page Changed", symbol: "arrow.trianglehead.clockwise", message: "Open Images on Page again to choose pictures from the current page.", tint: Self.tint) }
                else if shown.isEmpty { nothing }
                else { grid }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .pageBackground(Self.tint)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Menu("Options", systemImage: "line.3.horizontal.decrease") {
                        Toggle("Large Only", isOn: $largeOnly)
                        if !model.privateLibrary { Toggle("Save into a Folder for This Page", isOn: $folder) }
                    }
                    Button(allChosen ? "Select None" : "Select All") { chosen = allChosen ? [] : Set(shown.map(\.url)) }.disabled(shown.isEmpty)
                }
            }
            .safeAreaBar(edge: .bottom) { if current, count > 0 { saveButton.arrives(y: 40, scale: 0.94, anchor: .bottom) } }
            .motion(Design.Motion.quick, value: chosen)
            .motion(value: largeOnly)
        }
        .message("Couldn’t Save Images", $saveIssue)
        .task {
            guard let document = model.documentStamp(for: model.selectedTab) else { images = []; return }
            owner = document
            images = await model.pageImages(tab: document.tab)
        }
    }

    private static let tint = Design.Topic.pictures.color

    private var nothing: some View {
        let small = largeOnly && images?.isEmpty == false
        return EmptyState("No Images Here", symbol: "photo", message: small ? "Only small images were found." : "Scroll the page so its images load, then try again.", tint: Self.tint) {
            if small { Button("Show Small Images") { largeOnly = false }.primaryAction() }
        }
    }
    private var saveButton: some View {
        Button {
            guard let owner else { return }
            if let reason = model.downloadImages(shown.filter { chosen.contains($0.url) }, folder: folder, owner: owner) {
                saveIssue = reason
                Haptics.failure()
                return
            }
            Haptics.success()
            showDownloads()
        } label: {
            Label(count == 1 ? "Save 1 Image" : "Save \(count) Images", systemImage: "square.and.arrow.down").contentTransition(.numericText(value: Double(count)))
        }
        .primaryAction()
        .padding(.bottom, Design.Space.m)
        .accessibilityIdentifier("images.save")
    }

    private var count: Int { shown.count { chosen.contains($0.url) } }
    private var allChosen: Bool { !shown.isEmpty && count == shown.count }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: Design.Space.s)], spacing: Design.Space.s) {
                ForEach(shown) { image in
                    let selected = chosen.contains(image.url)
                    Button { Haptics.select(); if selected { chosen.remove(image.url) } else { chosen.insert(image.url) } } label: {
                        PageImageCell(model: model, image: image, source: owner?.tab, page: owner?.address, generation: owner?.generation ?? 0, previews: previews)
                            .overlay(alignment: .topTrailing) { SelectionMark(selected: selected, onPicture: true).padding(7) }
                            .overlay { RoundedRectangle.rounded().strokeBorder(Design.accent, lineWidth: selected ? 3 : 0) }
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
                else { Image(systemName: failed ? "photo.badge.exclamationmark" : "photo").font(.title2).foregroundStyle(Design.Topic.pictures.color.opacity(0.5)) }
            }
            .overlay(alignment: .bottomLeading) {
                if image.width > 0 {
                    Text("\(image.width) × \(image.height)").font(.caption2.weight(.semibold)).monospacedDigit().foregroundStyle(.white)
                        .padding(.horizontal, 7).padding(.vertical, 3).background(.black.opacity(0.55), in: Capsule()).padding(6)
                }
            }
            .clipShape(.rounded())
            .contentShape(.rounded())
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
