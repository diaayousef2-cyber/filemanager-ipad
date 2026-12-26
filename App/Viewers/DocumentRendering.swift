import Foundation
import CoreGraphics
import PDFKit
import FileManagerCore

/// PDFKit's native URL-backed document retains search, text selection and links
/// without eagerly copying a large public PDF through a bounded Data buffer.
final class OpenedPDF: @unchecked Sendable {
    let document: PDFDocument
    let contents: [PDFChapter]
    private init(_ document: PDFDocument) { self.document = document; contents = PDFChapter.all(in: document) }
    static func load(_ file: OpenFile) async throws -> OpenedPDF {
        try await BackgroundWork.run {
            try Task.checkCancellation()
            let document: PDFDocument?
            if let url = file.url { document = PDFDocument(url: url) }
            else { document = PDFDocument(data: try file.data(limit: Int(SeekablePrivatePDF.nativePrivateLimit))) }
            guard let document else { throw FMError.unsupported("This PDF cannot be opened.") }
            return OpenedPDF(document)
        }
    }
}

/// A line of a PDF's own table of contents.
struct PDFChapter: Sendable, Equatable {
    let title: String, page: Int, depth: Int
    static let limit = 3_000
    private static let visitLimit = limit * 8 // Unnamed headings still consume time and may be arbitrarily numerous.
    static func all(in document: PDFDocument) -> [Self] {
        var found: [Self] = [], visits = 0
        func add(_ outline: PDFOutline, _ depth: Int) {
            guard depth < 16 else { return }
            for index in 0..<outline.numberOfChildren {
                guard found.count < limit, visits < visitLimit, !Task.isCancelled else { return }; visits += 1
                guard let child = outline.child(at: index) else { continue }
                if let page = child.destination?.page ?? (child.action as? PDFActionGoTo)?.destination.page {
                    let number = document.index(for: page), title = (child.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if number != NSNotFound, !title.isEmpty { found.append(Self(title: title, page: number + 1, depth: depth)) }
                }
                add(child, depth + 1)
            }
        }
        if let root = document.outlineRoot { add(root, 0) }
        return found
    }
    /// The same from Core Graphics, for private files that are read page by page.
    static func all(in document: CGPDFDocument) -> [Self] {
        var found: [Self] = [], visits = 0
        func add(_ entry: [String: Any], _ depth: Int) {
            guard depth < 16 else { return }
            for child in entry[kCGPDFOutlineChildren as String] as? [[String: Any]] ?? [] {
                guard found.count < limit, visits < visitLimit, !Task.isCancelled else { return }; visits += 1
                if let page = child[kCGPDFOutlineDestination as String] as? Int, (1...max(1, document.numberOfPages)).contains(page),
                   let title = (child[kCGPDFOutlineTitle as String] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                    found.append(Self(title: title, page: page, depth: depth))
                }
                add(child, depth + 1)
            }
        }
        if let root = document.outline as? [String: Any] { add(root, 0) }
        return found
    }
}

/// Public files stay URL-backed at every size; small private documents keep
/// native text selection and links. Only larger private files use seekable pages.
enum PDFPresentation: Sendable {
    case native(OpenedPDF)
    case paged(SeekablePrivatePDF)
    static func open(_ file: OpenFile) async throws -> Self {
        if let reader = file.reader, reader.size > SeekablePrivatePDF.nativePrivateLimit {
            return .paged(try await SeekablePrivatePDF.open(file))
        }
        return .native(try await OpenedPDF.load(file))
    }
}

enum DocumentRendering {
    /// Draw the top square directly into the bounded output. The data provider
    /// reads only the ranges Core Graphics asks for, also for large private PDFs.
    static func firstPage(_ file: OpenFile, side: Int) -> CGImage? {
        guard (1...1024).contains(side), !Task.isCancelled, let provider = file.seekableProvider(),
              let pdf = CGPDFDocument(provider), !pdf.isEncrypted || pdf.isUnlocked,
              let page = pdf.page(at: 1) else { return nil }
        let box = page.getBoxRect(.cropBox).standardized
        let rotated = page.rotationAngle % 180 != 0
        let width = rotated ? box.height : box.width, height = rotated ? box.width : box.height
        guard width.isFinite, height.isFinite, width > 0, height > 0,
              let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let s = CGFloat(side), scale = s / min(width, height)
        let w = width * scale, h = height * scale
        guard w.isFinite, h.isFinite, !Task.isCancelled else { return nil }
        context.setFillColor(gray: 1, alpha: 1); context.fill(CGRect(x: 0, y: 0, width: s, height: s))
        let target = CGRect(x: (s - w) / 2, y: s - h, width: w, height: h)
        fit(page, CGSize(width: width, height: height), into: target, context)
        context.drawPDFPage(page)
        return Task.isCancelled ? nil : context.makeImage()
    }
    /// Makes `page`, whose visible size (turned) is `media`, fill `target`. Core Graphics' own transform only ever makes
    /// a page smaller: a larger target would show it at its own size in the middle of white.
    static func fit(_ page: CGPDFPage, _ media: CGSize, into target: CGRect, _ context: CGContext) {
        context.translateBy(x: target.minX, y: target.minY)
        context.scaleBy(x: target.width / media.width, y: target.height / media.height)
        context.concatenate(page.getDrawingTransform(.cropBox, rect: CGRect(origin: .zero, size: media), rotate: 0, preserveAspectRatio: true))
    }
}

/// Only Quick Look needs a real decrypted URL. The lease owns its unique
/// protected directory even between an asynchronous copy and UI presentation.
final class ProtectedPreviewFile: @unchecked Sendable {
    let url: URL
    private let directory: URL
    private init(directory: URL, name: String) { self.directory = directory; url = directory.appendingPathComponent(name) }
    deinit { try? FileManager.default.removeItem(at: directory) }
    static func make(_ file: OpenFile, root: URL = FileManager.default.temporaryDirectory.appendingPathComponent("Preview", isDirectory: true)) async throws -> ProtectedPreviewFile {
        guard let reader = file.reader, file.entry.kind == .document else { throw FMError.invalidData }
        try PathPolicy.filename(file.entry.name)
        return try await BackgroundWork.run {
            try Task.checkCancellation()
            let fm = FileManager.default, directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
            let result = ProtectedPreviewFile(directory: directory, name: file.entry.name)
            try AppModel.write(reader, to: result.url)
            try Task.checkCancellation()
            return result
        }
    }
}
