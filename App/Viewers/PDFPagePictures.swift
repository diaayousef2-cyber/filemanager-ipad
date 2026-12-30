import CoreGraphics
import FileManagerCore
import SwiftUI

/// Small pictures of a document's pages, for public and private files alike. They are drawn one after another as they
/// come into view, from an opening of the file of their own, so the page being read never waits for them, and they
/// exist in memory only.
@MainActor final class PDFPagePictures {
    /// Points of the longer side times three, enough for every screen.
    static let edge = 420
    private let file: OpenFile
    private var opening: Task<SeekablePrivatePDF, Error>?
    /// Emptied by itself when memory runs short.
    private let made = NSCache<NSNumber, UIImage>()
    init(_ file: OpenFile) { self.file = file; made.totalCostLimit = 48 * 1_048_576 }

    /// The overview can outlive its originating sheet during a lock or library change.
    /// Use the same live-reader check on a RAM hit as on a newly rendered private page.
    private func validateSource() throws {
        guard let reader = file.reader else { return }
        do { _ = try reader.read(offset: 0, count: 0) } // Checks revocation without reading the file.
        catch { made.removeAllObjects(); throw error }
    }
    func known(_ page: Int) -> UIImage? {
        guard let image = made.object(forKey: page as NSNumber) else { return nil }
        do { try validateSource(); return image } catch { return nil }
    }
    /// A page that has left the screen again is skipped.
    func picture(_ page: Int) async throws -> UIImage {
        try Task.checkCancellation(); try validateSource()
        if let image = made.object(forKey: page as NSNumber) { return image }
        let image = UIImage(cgImage: try await document().thumbnail(page: page, edge: Self.edge))
        try Task.checkCancellation(); try validateSource()
        made.setObject(image, forKey: page as NSNumber, cost: (image.cgImage?.bytesPerRow ?? 0) * (image.cgImage?.height ?? 0))
        return image
    }
    private func document() async throws -> SeekablePrivatePDF {
        let task = opening ?? Task { [file] in try await SeekablePrivatePDF.open(file) }
        opening = task
        do { return try await task.value } catch { opening = nil; throw error }
    }
}

/// Opens the pictures of all pages. Not there for a document of one page.
struct PDFPagesButton: View {
    let pictures: PDFPagePictures
    let count: Int
    @Binding var page: Int
    @State private var shown = false
    var body: some View {
        if count > 1 {
            IconButton("Pages", symbol: "square.grid.2x2") { shown = true }.accessibilityIdentifier("pdf.pages")
                .keyboardShortcut("2", modifiers: [.command, .option])
                .popover(isPresented: $shown) { PDFPagesPanel(pictures: pictures, count: count, page: $page, shown: $shown) }
        }
    }
}

private struct PDFPagesPanel: View {
    let pictures: PDFPagePictures
    let count: Int
    @Binding var page: Int
    @Binding var shown: Bool
    var body: some View {
        PanelSheet("Pages", size: .popover, close: .none) {
            ScrollViewReader { reader in
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: Design.Space.m)], spacing: Design.Space.l) {
                        ForEach(1...count, id: \.self) { number in
                            PDFPageTile(pictures: pictures, number: number, present: number == page) { page = number; shown = false }
                        }
                    }
                    .padding(Design.Space.l)
                }
                .onAppear { reader.scrollTo(page, anchor: .center) }
            }
        }
    }
}

private struct PDFPageTile: View {
    let pictures: PDFPagePictures
    let number: Int
    /// The page that is being read.
    let present: Bool
    let open: () -> Void
    @State private var image: UIImage?
    @State private var failed = false
    var body: some View {
        Button(action: open) {
            VStack(spacing: Design.Space.s) {
                picture.frame(maxWidth: .infinity).frame(height: 136)
                Text(number.formatted()).font(.footnote.weight(present ? .bold : .regular)).monospacedDigit()
                    .foregroundStyle(present ? Design.onAccent : Color.secondary)
                    .padding(.horizontal, Design.Space.s).padding(.vertical, Design.Space.xxs)
                    .background { if present { Capsule().fill(Design.accent) } }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressCard).hovers(.lift, radius: Design.Radius.small)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Page \(number)")
        .accessibilityAddTraits(present ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { open() }
        .accessibilityIdentifier("pdf.page.\(number)")
        .task {
            image = pictures.known(number)
            guard image == nil else { return }
            do { let made = try await pictures.picture(number); if !Task.isCancelled { image = made } }
            catch { if !Task.isCancelled { failed = true } }
        }
        // A list of hundreds of pages holds only what is seen; the pictures made last are kept by `PDFPagePictures`.
        .onDisappear { image = nil }
    }
    @ViewBuilder private var picture: some View {
        if let image {
            Image(uiImage: image).resizable().scaledToFit()
                .clipShape(.rounded(Design.Radius.small))
                .overlay { RoundedRectangle.rounded(Design.Radius.small).strokeBorder(present ? Design.accent : Design.hairline, lineWidth: present ? 3 : 1) }
        } else {
            // About the shape of a page until it is there; one that cannot be drawn still opens.
            RoundedRectangle.rounded(Design.Radius.small).fill(Design.fill)
                .overlay { if failed { Image(systemName: "doc").foregroundStyle(.secondary) } }
                .aspectRatio(0.72, contentMode: .fit)
        }
    }
}
