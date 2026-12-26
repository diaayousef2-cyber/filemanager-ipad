import SwiftUI
import UIKit
import FileManagerCore

/// The long-press preview: the poster for pictures, videos, PDFs and documents, the opening
/// text of text files, an icon card otherwise. Built on demand; nothing is kept.
final class ItemPreviewController: UIHostingController<ItemPreview> {
    init(entry: ExplorerEntry, model: AppModel, scope: ExplorerPresentationScope) {
        super.init(rootView: ItemPreview(entry: entry, model: model, scope: scope))
        // Thumbnails are square; text shows a page of its start.
        preferredContentSize = entry.kind == .text ? CGSize(width: 420, height: 320) : CGSize(width: 384, height: 384)
    }
    @MainActor required dynamic init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

struct ItemPreview: View {
    let entry: ExplorerEntry
    let model: AppModel
    let scope: ExplorerPresentationScope
    private var visible: Bool { scope.permitsInteraction(in: model) }
    @State private var image: UIImage?
    @State private var excerpt: String?
    var body: some View {
        ZStack {
            Design.panel
            if !visible { Color.clear }
            else if let image { Image(uiImage: image).resizable().scaledToFill() }
            else if let excerpt {
                ScrollView { Text(excerpt).font(.system(.footnote, design: .monospaced)).frame(maxWidth: .infinity, alignment: .leading).padding(Design.Space.l) }
            } else {
                VStack(spacing: Design.Space.m) {
                    ExplorerArtworkImage(entry: entry, artwork: nil, style: TileStyle(session: scope.presentation, presentationVisible: false), model: model).frame(width: 150, height: 130)
                    Text(entry.name).font(.headline).multilineTextAlignment(.center).lineLimit(3)
                    Text(entry.secondaryLine).font(.subheadline).foregroundStyle(.secondary)
                }
                .padding(Design.Space.xl)
            }
        }
        .task(id: visible) {
            guard visible else { image = nil; excerpt = nil; return }
            await load()
        }
        .accessibilityHidden(!visible)
    }
    private func load() async {
        if entry.kind == .text {
            guard let file = try? await model.open(entry) else { return }
            defer { if let reader = file.reader { reader.revoke(); Task { await model.vault.release(reader) } } }
            guard visible, !Task.isCancelled else { return }
            let text = try? await BackgroundWork.run { try Self.excerpt(file, count: 4_096) }
            if let text, visible, !Task.isCancelled { excerpt = text }
            return
        }
        // The tile's picture shows at once while the larger one is read.
        image = ThumbnailLoader.shared.seed(entry, bucket: 768, session: scope.presentation, allowLive: false).image
        if let larger = await ThumbnailLoader.shared.image(for: entry, bucket: 768, model: model), visible, !Task.isCancelled { image = larger }
    }
    nonisolated static func excerpt(_ file: OpenFile, count: Int) throws -> String? {
        guard count > 0 else { return "" }
        let window = try prefix(file, count: count > Int.max - 4 ? count : count + 4)
        let data = Data(window.prefix(count))
        // When the cut crosses a UTF-8 scalar, finish just that scalar. Do not drop a genuine Latin-1
        // last character at EOF or reinterpret the rest of a UTF-8 page in a legacy encoding.
        if window.count > data.count, TextDecoding.decode(data) == nil {
            for extra in 1...min(3, window.count - data.count) {
                if let complete = String(data: window.prefix(data.count + extra), encoding: .utf8) { return complete }
            }
        }
        return TextDraft.decode(data)?.text
    }
    nonisolated static func prefix(_ file: OpenFile, count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        if let reader = file.reader { return try reader.read(offset: 0, count: min(count, Int(clamping: reader.size))) }
        guard let url = file.url else { return Data() }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try handle.read(upToCount: count) ?? Data()
    }
}
