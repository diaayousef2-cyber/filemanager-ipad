import CoreGraphics
import FileManagerCore
import Foundation

/// Large private documents have no cleartext URL for PDFKit. Keep Core Graphics' PDF
/// parser on one executor and supply authenticated ranges as it asks for them. The
/// app never materializes a decrypted document or allocates an image for every page.
actor SeekablePrivatePDF {
    struct RenderKey: Hashable { let page: Int; let edge: Int }
    nonisolated let pageCount: Int
    nonisolated let contents: [PDFChapter]
    nonisolated static let nativePrivateLimit: UInt64 = 24 * 1_048_576
    nonisolated static let cacheLimit = 36 * 1_048_576
    private let status: NativeReadStatus?
    private let document: CGPDFDocument
    private var recent: [(key: RenderKey, image: CGImage, cost: Int)] = []
    private(set) var cachedBytes = 0

    private init(_ document: CGPDFDocument, status: NativeReadStatus?) { self.document = document; self.status = status; pageCount = document.numberOfPages; contents = PDFChapter.all(in: document) }

    static func open(_ file: OpenFile) async throws -> SeekablePrivatePDF {
        try await BackgroundWork.run {
            try Task.checkCancellation()
            let status = file.reader.map(NativeReadStatus.init)
            guard let provider = file.seekableProvider(status: status), let document = CGPDFDocument(provider) else {
                try status?.check()
                throw FMError.unsupported("This PDF cannot be opened.")
            }
            guard !document.isEncrypted || document.isUnlocked else {
                throw FMError.unsupported("This PDF requires its own password. Export a copy to a PDF reader that accepts the document password.")
            }
            guard document.numberOfPages > 0 else { try status?.check(); throw FMError.invalidData }
            try Task.checkCancellation(); try status?.check()
            return SeekablePrivatePDF(document, status: status)
        }
    }

    func image(page number: Int, pixels: CGFloat) throws -> CGImage {
        try Task.checkCancellation(); try validateSource()
        guard (1...pageCount).contains(number) else { throw FMError.invalidData }
        let key = RenderKey(page: number, edge: PDFPageLayout.rasterBucket(for: pixels))
        if let index = recent.firstIndex(where: { $0.key == key }) {
            let entry = recent.remove(at: index); recent.append(entry); return entry.image
        }
        let result = try draw(number, edge: key.edge), cost = result.bytesPerRow * result.height
        // Cache only one resolution per page. Resizing or zooming must not strand
        // several full-screen copies of the very same page until a memory warning.
        if let previous = recent.firstIndex(where: { $0.key.page == number }) { cachedBytes -= recent.remove(at: previous).cost }
        while !recent.isEmpty && (recent.count >= 3 || cachedBytes + cost > Self.cacheLimit) { cachedBytes -= recent.removeFirst().cost }
        if cost <= Self.cacheLimit { recent.append((key, result, cost)); cachedBytes += cost }
        return result
    }
    /// A small picture for the overview of all pages, which keeps it itself.
    func thumbnail(page number: Int, edge: Int) throws -> CGImage {
        try Task.checkCancellation(); try validateSource()
        guard (1...pageCount).contains(number) else { throw FMError.invalidData }
        return try draw(number, edge: edge)
    }
    private func draw(_ number: Int, edge: Int) throws -> CGImage {
        guard let page = document.page(at: number) else { try validateSource(); throw FMError.invalidData }
        let box = page.getBoxRect(.cropBox).standardized, rotated = page.rotationAngle % 180 != 0
        let media = rotated ? CGSize(width: box.height, height: box.width) : box.size
        guard let size = PDFPageLayout.rasterSize(page: media, bucket: edge),
              let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw FMError.unsupported("This PDF page cannot be displayed.")
        }
        context.setFillColor(gray: 1, alpha: 1); context.fill(CGRect(origin: .zero, size: size))
        DocumentRendering.fit(page, media, into: CGRect(origin: .zero, size: size), context)
        try Task.checkCancellation(); context.drawPDFPage(page); try Task.checkCancellation(); try validateSource()
        guard let result = context.makeImage() else { throw FMError.invalidData }
        return result
    }

    private func validateSource() throws {
        do { try status?.check() } catch { dropCachedPages(); throw error }
    }
    func dropCachedPages() { recent.removeAll(); cachedBytes = 0 }
}
