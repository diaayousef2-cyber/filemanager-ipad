import Foundation
import CGuard

/// Filesystem metadata lives with the item, including its thumbnail and annotation.
/// The display path is deliberately tolerant; moves and destructive decisions
/// must use the strict path to distinguish absence from unreadable metadata.
enum ItemAttributes {
    static let thumbnail = "local.personal.filemanager.thumbnail"
    static let annotation = "local.personal.filemanager.annotation.v1"
    static let poster = "local.personal.filemanager.poster"

    private static func failure(_ result: Int64) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: Int32(clamping: -result)) ?? .EIO)
    }

    static func strictGet(_ name: String, at path: String) throws -> Data? {
        let size = fm_item_xattr_read(path, name, nil, 0)
        if fm_item_xattr_missing(size) != 0 { return nil }
        guard size >= 0 else { throw failure(size) }
        guard size <= 64 * 1_024 else { throw FMError.tooLarge }
        if size == 0 { return Data() }
        var data = Data(count: Int(size))
        let read = data.withUnsafeMutableBytes { fm_item_xattr_read(path, name, $0.baseAddress, $0.count) }
        guard read >= 0 else { throw failure(read) }
        guard read == size else { throw FMError.conflict }
        return data
    }

    static func get(_ name: String, at path: String) -> Data? { try? strictGet(name, at: path) }

    static func strictAnnotation(at path: String, kind: FileKind? = nil) throws -> ItemAnnotation? {
        guard let data = try strictGet(annotation, at: path) else { return nil }
        let decoded = try ItemAnnotation.decode(data, privateMode: false)
        try decoded.validate(privateMode: false, kind: kind)
        return decoded
    }

    static func annotation(at path: String) -> ItemAnnotation? { try? strictAnnotation(at: path) }

    static func set(_ name: String, _ value: Data?, at path: String) throws {
        let status: Int32
        if let value {
            status = value.withUnsafeBytes { fm_item_xattr_write(path, name, $0.baseAddress, $0.count) }
        } else {
            status = fm_item_xattr_remove(path, name)
            if fm_item_xattr_missing(Int64(status)) != 0 { return }
        }
        guard status == 0 else { throw failure(Int64(status)) }
    }

    static func strictThumbnail(at path: String, video: Bool, image: Bool = false) throws -> ThumbnailChoice? {
        guard video || image else { return nil }
        if let data = try strictGet(thumbnail, at: path) {
            guard let choice = ThumbnailChoice(encoded: data) else { throw FMError.invalidData }
            return choice
        }
        guard video, let data = try strictGet(poster, at: path) else { return nil }
        guard let text = String(data: data, encoding: .utf8), let seconds = Double(text), seconds.isFinite, seconds >= 0 else { throw FMError.invalidData }
        return ThumbnailChoice(mode: .still, revision: ThumbnailChoice.legacy, start: seconds)
    }

    static func thumbnail(at path: String, video: Bool, image: Bool = false) -> ThumbnailChoice? {
        try? strictThumbnail(at: path, video: video, image: image)
    }
}
