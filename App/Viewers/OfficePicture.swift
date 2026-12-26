import Compression
import FileManagerCore
import ImageIO
import UIKit

/// The first page of an Office or OpenDocument file without Quick Look, which needs a readable file on disk: the
/// picture the program put into the file, or else its first lines drawn on a page. Reads only the parts it needs,
/// so it also works on encrypted files, in memory.
enum OfficePicture {
    static func supports(_ ext: String) -> Bool { OfficeText.readable(ext) }

    static func firstPage(_ file: OpenFile, side: Int) throws -> CGImage? {
        guard (1...1024).contains(side) else { return nil }
        let source = try FileBytes(file)
        guard source.size > 0 else { return nil }
        let zip = try ZipDirectory(size: source.size, read: source.read)
        var parts: [String: ZipDirectory.Entry] = [:]
        let partName = OfficeText.part(for: file.entry.ext)
        var wanted = Set(OfficeText.pictures); wanted.insert(OfficeText.sharedStrings.lowercased())
        if let partName { wanted.insert(partName.lowercased()) }
        for (offset, entry) in zip.entries.enumerated() {
            if offset & 255 == 0 { try Task.checkCancellation() }
            guard !entry.folder else { continue }
            let key = entry.path.lowercased()
            if wanted.contains(key) { parts[key] = entry }
        }
        func data(_ name: String, limit: Int, prefix: Bool = false) throws -> Data? {
            guard let entry = parts[name.lowercased()] else { return nil }
            return try zip.data(entry, limit: limit, prefix: prefix, read: source.read, inflate: inflate)
        }
        for name in OfficeText.pictures {
            guard let bytes = try? data(name, limit: 16 * 1_048_576), let picture = decoded(bytes, side: side) else { continue }
            return SquareRenderer.top(picture, side: side)
        }
        guard let part = partName, let xml = try data(part, limit: 2 * 1_048_576, prefix: true) else { return nil }
        let table = part.hasPrefix("xl/")
        let shared = table ? (try? data(OfficeText.sharedStrings, limit: 4 * 1_048_576, prefix: true)).map { OfficeText.strings($0) } ?? [] : []
        try Task.checkCancellation()
        let lines = OfficeText.lines(xml, shared: shared, limit: 40)
        return lines.isEmpty ? nil : page(lines, side: side, table: table)
    }

    private static func decoded(_ data: Data, side: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary), CGImageSourceGetCount(source) > 0 else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: side * 2,
                                                               kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }
    private static func page(_ lines: [String], side: Int, table: Bool) -> CGImage? {
        let edge = CGFloat(side), margin = edge * 0.09, text = NSMutableAttributedString()
        for (index, line) in lines.enumerated() {
            let title = index == 0 && !table && line.count < 80
            let style = NSMutableParagraphStyle()
            style.paragraphSpacing = edge * 0.018; style.lineBreakMode = table ? .byClipping : .byWordWrapping
            style.alignment = .natural; style.baseWritingDirection = .natural
            if table { style.tabStops = (1...6).map { NSTextTab(textAlignment: .natural, location: CGFloat($0) * edge * 0.27) } }
            text.append(NSAttributedString(string: line + "\n", attributes: [.font: UIFont.systemFont(ofSize: edge * (title ? 0.062 : 0.042), weight: title ? .semibold : .regular),
                                                                             .foregroundColor: UIColor(white: title ? 0.1 : 0.25, alpha: 1), .paragraphStyle: style]))
        }
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
        let size = CGSize(width: edge, height: edge)
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill(); context.fill(CGRect(origin: .zero, size: size))
            text.draw(with: CGRect(x: margin, y: margin, width: edge - margin * 2, height: edge - margin), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], context: nil)
        }.cgImage
    }
    /// Never more than `limit` bytes, whatever the file claims.
    static func inflate(_ data: Data, _ limit: Int) throws -> Data {
        guard !data.isEmpty, limit > 0 else { return Data() }
        var output = Data(count: limit)
        let count = output.withUnsafeMutableBytes { target in
            data.withUnsafeBytes { source -> Int in
                guard let to = target.bindMemory(to: UInt8.self).baseAddress, let from = source.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(to, limit, from, data.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard count > 0 else { throw FMError.invalidData }
        return count == limit ? output : output.prefix(count)
    }
}

/// Any part of an open file, from the disk or through the decrypting reader.
final class FileBytes {
    let size: UInt64
    private let reader: CryptoReader?
    private let handle: FileHandle?
    init(_ file: OpenFile) throws {
        reader = file.reader
        if let reader = file.reader { size = reader.size; handle = nil }
        else {
            guard let url = file.url else { throw FMError.invalidData }
            let handle = try FileHandle(forReadingFrom: url)
            self.handle = handle; size = try handle.seekToEnd()
        }
    }
    deinit { try? handle?.close() }
    func read(_ offset: UInt64, _ count: Int) throws -> Data {
        guard offset <= size, count > 0 else { return Data() }
        let amount = Int(min(UInt64(count), size - offset))
        guard amount > 0 else { return Data() }
        if let reader { return try reader.read(offset: offset, count: amount) }
        guard let handle else { throw FMError.invalidData }
        try handle.seek(toOffset: offset)
        return try BoundedIO.readUpTo(handle, count: amount)
    }
}
