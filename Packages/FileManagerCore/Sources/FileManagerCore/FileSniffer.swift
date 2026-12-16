import Foundation

/// Guesses a file extension from the first bytes of a file, for files rescued without
/// their name. Covers the formats people keep in a file manager; anything else is "txt"
/// when it reads as UTF-8 text, otherwise "bin". Pure and bounded: only `prefix` bytes
/// are examined.
public enum FileSniffer {
    public static let prefix = 512

    public static func fileExtension(for head: Data) -> String {
        let bytes = [UInt8](head.prefix(prefix))
        func starts(_ signature: [UInt8], at offset: Int = 0) -> Bool {
            bytes.count >= offset + signature.count && Array(bytes[offset..<(offset + signature.count)]) == signature
        }
        func ascii(_ text: String, at offset: Int = 0) -> Bool { starts(Array(text.utf8), at: offset) }
        if starts([0xFF, 0xD8, 0xFF]) { return "jpg" }
        if starts([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return "png" }
        if ascii("GIF87a") || ascii("GIF89a") { return "gif" }
        if ascii("%PDF-") { return "pdf" }
        if ascii("ftyp", at: 4), bytes.count >= 12 {
            let brand = String(decoding: bytes[8..<12], as: UTF8.self)
            switch brand {
            case "heic", "heix", "hevc", "heim", "heis", "mif1", "msf1": return "heic"
            case "avif", "avis": return "avif"
            case "qt  ": return "mov"
            case "M4A ", "M4B ": return "m4a"
            case "crx ": return "cr3"
            default: return "mp4"
            }
        }
        if ascii("RIFF"), bytes.count >= 12 {
            if ascii("WEBP", at: 8) { return "webp" }
            if ascii("AVI ", at: 8) { return "avi" }
            if ascii("WAVE", at: 8) { return "wav" }
        }
        if starts([0x1A, 0x45, 0xDF, 0xA3]) {
            return bytes.count >= 40 && String(decoding: bytes.prefix(40), as: UTF8.self).contains("webm") ? "webm" : "mkv"
        }
        if ascii("fLaC") { return "flac" }
        if ascii("OggS") { return "ogg" }
        if ascii("ID3") || (bytes.count >= 2 && bytes[0] == 0xFF && bytes[1] & 0xE0 == 0xE0) { return "mp3" }
        if starts([0x50, 0x4B, 0x03, 0x04]) || starts([0x50, 0x4B, 0x05, 0x06]) { return "zip" }
        if ascii("Rar!") { return "rar" }
        if starts([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]) { return "7z" }
        if starts([0x1F, 0x8B]) { return "gz" }
        if ascii("ustar", at: 257) { return "tar" }
        if starts([0x49, 0x49, 0x2A, 0x00]) || starts([0x4D, 0x4D, 0x00, 0x2A]) { return "tif" }
        if ascii("BM"), bytes.count >= 14, bytes[6..<10].allSatisfy({ $0 == 0 }) { return "bmp" }
        if ascii("<!DOCTYPE html") || ascii("<!doctype html") || ascii("<html") { return "html" }
        // Plain text: no NUL bytes and valid UTF-8 (allowing a character cut at the end).
        if !bytes.isEmpty, !bytes.contains(0) {
            var trimmed = bytes
            for _ in 0..<3 where String(validating: trimmed, as: UTF8.self) == nil && !trimmed.isEmpty { trimmed.removeLast() }
            if !trimmed.isEmpty, String(validating: trimmed, as: UTF8.self) != nil { return "txt" }
        }
        return "bin"
    }
}
