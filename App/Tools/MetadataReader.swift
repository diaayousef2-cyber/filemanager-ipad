import SwiftUI
import AVFoundation
import ImageIO
import PDFKit
import FileManagerCore

/// One line of Get Info.
struct InfoRow: Identifiable, Equatable, Sendable {
    let label: String
    let value: String
    var id: String { label }
}

/// A titled group of lines, such as "Video" or "Camera".
struct InfoGroup: Identifiable, Equatable, Sendable {
    let title: String
    var rows: [InfoRow]
    var id: String { title }
}

/// Reads what a file says about itself, for Get Info: dimensions, codecs and lengths of media,
/// camera details of photos, PDF document details, archive contents and text counts. Works
/// for both libraries; private files are read through their decrypting reader, in memory, and
/// nothing is written anywhere.
enum MetadataReader {
    static func groups(for entry: ExplorerEntry, model: AppModel) async -> [InfoGroup] {
        guard !entry.folder else { return [] }
        let file: OpenFile
        do { file = try await model.open(entry) } catch { return [] }
        defer { if let reader = file.reader { reader.revoke(); Task { await model.vault.release(reader) } } }
        do {
            switch entry.kind {
            case .image: return try await image(file)
            case .video, .audio: return await media(file)
            case .pdf: return try await pdf(file)
            case .archive: return try await archive(file)
            case .text, .html: return try await text(file)
            case .document, .folder: return []
            }
        } catch { return [] }
    }

    // MARK: Images

    private static func image(_ file: OpenFile) async throws -> [InfoGroup] {
        try await BackgroundWork.run {
            let source: CGImageSource?
            if let url = file.url { source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) }
            else { source = CGImageSourceCreateWithData(try file.data(limit: DeviceBudget.imageBytes) as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) }
            guard let source, CGImageSourceGetCount(source) > 0 else { return [] }
            var properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] ?? [:]
            properties["FrameCount"] = CGImageSourceGetCount(source)
            return imageGroups(properties)
        }
    }
    static func imageGroups(_ properties: [String: Any]) -> [InfoGroup] {
        var picture: [InfoRow] = []
        if let width = properties[kCGImagePropertyPixelWidth as String] as? Int, let height = properties[kCGImagePropertyPixelHeight as String] as? Int {
            picture.append(InfoRow(label: "Dimensions", value: "\(width) × \(height)"))
            let megapixels = Double(width * height) / 1_000_000
            if megapixels >= 0.1 { picture.append(InfoRow(label: "Resolution", value: megapixels.formatted(.number.precision(.fractionLength(1))) + " MP")) }
        }
        if let frames = properties["FrameCount"] as? Int, frames > 1 { picture.append(InfoRow(label: "Frames", value: String(frames))) }
        if let model = properties[kCGImagePropertyColorModel as String] as? String { picture.append(InfoRow(label: "Color", value: model + ((properties[kCGImagePropertyDepth as String] as? Int).map { ", \($0)-bit" } ?? ""))) }
        if let profile = properties[kCGImagePropertyProfileName as String] as? String { picture.append(InfoRow(label: "Profile", value: profile)) }
        if let dpi = properties[kCGImagePropertyDPIWidth as String] as? Double, dpi > 0 { picture.append(InfoRow(label: "Density", value: "\(Int(dpi.rounded())) dpi")) }

        var camera: [InfoRow] = []
        let tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any] ?? [:]
        let exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        let make = (tiff[kCGImagePropertyTIFFMake as String] as? String)?.trimmingCharacters(in: .whitespaces)
        let model = (tiff[kCGImagePropertyTIFFModel as String] as? String)?.trimmingCharacters(in: .whitespaces)
        if let model { camera.append(InfoRow(label: "Camera", value: make.map { model.hasPrefix($0) ? model : $0 + " " + model } ?? model)) }
        if let lens = exif[kCGImagePropertyExifLensModel as String] as? String { camera.append(InfoRow(label: "Lens", value: lens)) }
        var exposure: [String] = []
        if let focal = exif[kCGImagePropertyExifFocalLength as String] as? Double { exposure.append(focal.formatted(.number.precision(.fractionLength(0...1))) + " mm") }
        if let aperture = exif[kCGImagePropertyExifFNumber as String] as? Double { exposure.append("ƒ/" + aperture.formatted(.number.precision(.fractionLength(0...1)))) }
        if let time = exif[kCGImagePropertyExifExposureTime as String] as? Double, time > 0 { exposure.append(shutter(time)) }
        if let iso = (exif[kCGImagePropertyExifISOSpeedRatings as String] as? [Int])?.first { exposure.append("ISO \(iso)") }
        if !exposure.isEmpty { camera.append(InfoRow(label: "Exposure", value: exposure.joined(separator: "  "))) }
        if let taken = exif[kCGImagePropertyExifDateTimeOriginal as String] as? String { camera.append(InfoRow(label: "Taken", value: exifDate(taken) ?? taken)) }
        if let software = tiff[kCGImagePropertyTIFFSoftware as String] as? String { camera.append(InfoRow(label: "Software", value: software)) }

        var place: [InfoRow] = []
        if let gps = properties[kCGImagePropertyGPSDictionary as String] as? [String: Any],
           let latitude = gps[kCGImagePropertyGPSLatitude as String] as? Double, let longitude = gps[kCGImagePropertyGPSLongitude as String] as? Double {
            let north = (gps[kCGImagePropertyGPSLatitudeRef as String] as? String) != "S"
            let east = (gps[kCGImagePropertyGPSLongitudeRef as String] as? String) != "W"
            place.append(InfoRow(label: "Coordinates", value: coordinate(latitude, positive: north, letters: ("N", "S")) + ", " + coordinate(longitude, positive: east, letters: ("E", "W"))))
            if let altitude = gps[kCGImagePropertyGPSAltitude as String] as? Double { place.append(InfoRow(label: "Altitude", value: "\(Int(altitude.rounded())) m")) }
        }
        return [InfoGroup(title: "Picture", rows: picture), InfoGroup(title: "Camera", rows: camera), InfoGroup(title: "Location", rows: place)].filter { !$0.rows.isEmpty }
    }
    /// "1/250 s" for short exposures, "2.5 s" for long ones.
    static func shutter(_ seconds: Double) -> String {
        if seconds >= 0.5 { return seconds.formatted(.number.precision(.fractionLength(0...1))) + " s" }
        return "1/\(Int((1 / seconds).rounded())) s"
    }
    static func coordinate(_ degrees: Double, positive: Bool, letters: (String, String)) -> String {
        abs(degrees).formatted(.number.precision(.fractionLength(5))) + "° " + (positive ? letters.0 : letters.1)
    }
    /// EXIF dates ("2024:05:01 14:03:22") in the reader's own format.
    static func exifDate(_ text: String) -> String? {
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return formatter.date(from: text)?.formatted(date: .abbreviated, time: .shortened)
    }

    // MARK: Video and audio

    private static func media(_ file: OpenFile) async -> [InfoGroup] {
        var loader: EncryptedAssetLoader?
        let asset: AVURLAsset
        if let reader = file.reader { let made = EncryptedAssetLoader(reader: reader, name: file.entry.name); loader = made; asset = made.asset }
        else if let url = file.url { asset = AVURLAsset(url: url) }
        else { return [] }
        defer { withExtendedLifetime(loader) {} }
        guard let duration = try? await asset.load(.duration) else {
            return [InfoGroup(title: "Media", rows: [InfoRow(label: "Details", value: "Not available for this format")])]
        }
        var general: [InfoRow] = []
        if duration.isNumeric, duration.seconds > 0 { general.append(InfoRow(label: "Duration", value: PlayerTime.text(duration.seconds))) }
        var groups: [InfoGroup] = []
        if let track = try? await asset.loadTracks(withMediaType: .video).first {
            var rows: [InfoRow] = []
            if let size = try? await track.load(.naturalSize), let transform = try? await track.load(.preferredTransform) {
                let shown = size.applying(transform)
                rows.append(InfoRow(label: "Dimensions", value: "\(Int(abs(shown.width).rounded())) × \(Int(abs(shown.height).rounded()))"))
            }
            if let rate = try? await track.load(.nominalFrameRate), rate > 0 { rows.append(InfoRow(label: "Frame rate", value: Double(rate).formatted(.number.precision(.fractionLength(0...2))) + " fps")) }
            if let codec = await codecName(track) { rows.append(InfoRow(label: "Codec", value: codec)) }
            if let bits = try? await track.load(.estimatedDataRate), bits > 0 { rows.append(InfoRow(label: "Bit rate", value: bitrate(Double(bits)))) }
            groups.append(InfoGroup(title: "Video", rows: rows))
        }
        if let track = try? await asset.loadTracks(withMediaType: .audio).first {
            var rows: [InfoRow] = []
            if let codec = await codecName(track) { rows.append(InfoRow(label: "Codec", value: codec)) }
            if let formats = try? await track.load(.formatDescriptions), let format = formats.first,
               let basic = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee {
                if basic.mChannelsPerFrame > 0 { rows.append(InfoRow(label: "Channels", value: channels(Int(basic.mChannelsPerFrame)))) }
                if basic.mSampleRate > 0 { rows.append(InfoRow(label: "Sample rate", value: (basic.mSampleRate / 1000).formatted(.number.precision(.fractionLength(0...1))) + " kHz")) }
            }
            if let bits = try? await track.load(.estimatedDataRate), bits > 0 { rows.append(InfoRow(label: "Bit rate", value: bitrate(Double(bits)))) }
            groups.append(InfoGroup(title: "Audio", rows: rows))
        }
        if let metadata = try? await asset.load(.commonMetadata) {
            var tags: [InfoRow] = []
            for (key, label) in [(AVMetadataKey.commonKeyTitle, "Title"), (.commonKeyArtist, "Artist"), (.commonKeyAlbumName, "Album"), (.commonKeyCreator, "Creator")] {
                if let item = AVMetadataItem.metadataItems(from: metadata, withKey: key, keySpace: .common).first,
                   let value = try? await item.load(.stringValue), !value.isEmpty { tags.append(InfoRow(label: label, value: value)) }
            }
            if !tags.isEmpty { groups.append(InfoGroup(title: "Tags", rows: tags)) }
        }
        return ([InfoGroup(title: "Media", rows: general)] + groups).filter { !$0.rows.isEmpty }
    }
    private static func codecName(_ track: AVAssetTrack) async -> String? {
        guard let formats = try? await track.load(.formatDescriptions), let format = formats.first else { return nil }
        return codecName(fourCC: CMFormatDescriptionGetMediaSubType(format))
    }
    /// Readable names for the common four-character codec codes.
    static func codecName(fourCC code: FourCharCode) -> String {
        let text = fourCCString(code)
        let names: [String: String] = [
            "avc1": "H.264", "avc3": "H.264", "hvc1": "HEVC (H.265)", "hev1": "HEVC (H.265)", "dvh1": "Dolby Vision (HEVC)", "av01": "AV1", "vp09": "VP9",
            "mp4v": "MPEG-4 Part 2", "jpeg": "Motion JPEG", "apcn": "ProRes 422", "apch": "ProRes 422 HQ", "apcs": "ProRes 422 LT", "apco": "ProRes 422 Proxy",
            "ap4h": "ProRes 4444", "ap4x": "ProRes 4444 XQ", "aprn": "ProRes RAW", "mp4a": "AAC", "aac ": "AAC", ".mp3": "MP3", "alac": "Apple Lossless",
            "ac-3": "Dolby Digital", "ec-3": "Dolby Digital Plus", "opus": "Opus", "fLaC": "FLAC", "lpcm": "Linear PCM", "sowt": "PCM", "twos": "PCM", "in24": "PCM 24-bit"
        ]
        return names[text] ?? text.trimmingCharacters(in: .whitespaces).uppercased()
    }
    static func fourCCString(_ code: FourCharCode) -> String {
        let bytes = [UInt8((code >> 24) & 0xFF), UInt8((code >> 16) & 0xFF), UInt8((code >> 8) & 0xFF), UInt8(code & 0xFF)]
        return String(decoding: bytes.map { (32...126).contains($0) ? $0 : 63 }, as: UTF8.self)
    }
    static func bitrate(_ bitsPerSecond: Double) -> String {
        bitsPerSecond >= 1_000_000 ? (bitsPerSecond / 1_000_000).formatted(.number.precision(.fractionLength(1))) + " Mbit/s"
            : "\(Int((bitsPerSecond / 1000).rounded())) kbit/s"
    }
    static func channels(_ count: Int) -> String {
        switch count {
        case 1: return "Mono"
        case 2: return "Stereo"
        case 6: return "5.1"
        case 8: return "7.1"
        default: return "\(count) channels"
        }
    }

    // MARK: Documents

    private static func pdf(_ file: OpenFile) async throws -> [InfoGroup] {
        try await BackgroundWork.run {
            let document: PDFDocument?
            if let url = file.url { document = PDFDocument(url: url) }
            else { document = PDFDocument(data: try file.data(limit: DeviceBudget.documentBytes)) }
            guard let document else { return [] }
            var rows = [InfoRow(label: "Pages", value: String(document.pageCount))]
            let attributes = document.documentAttributes ?? [:]
            for (key, label) in [(PDFDocumentAttribute.titleAttribute, "Title"), (.authorAttribute, "Author"), (.creatorAttribute, "Created with"), (.producerAttribute, "Producer")] {
                if let value = attributes[key] as? String, !value.trimmingCharacters(in: .whitespaces).isEmpty { rows.append(InfoRow(label: label, value: value)) }
            }
            if let created = attributes[PDFDocumentAttribute.creationDateAttribute] as? Date { rows.append(InfoRow(label: "Written", value: created.formatted(date: .abbreviated, time: .shortened))) }
            rows.append(InfoRow(label: "Version", value: "PDF \(document.majorVersion).\(document.minorVersion)"))
            if document.isEncrypted { rows.append(InfoRow(label: "Protection", value: document.isLocked ? "Password required" : "Encrypted")) }
            return [InfoGroup(title: "Document", rows: rows)]
        }
    }
    private static func archive(_ file: OpenFile) async throws -> [InfoGroup] {
        guard let url = file.url else { return [InfoGroup(title: "Archive", rows: [InfoRow(label: "Contents", value: "Extract to see the contents")])] }
        do {
            let members = try await BackgroundWork.run { try ArchiveEngine.walk(url: url) }
            let files = members.filter { !$0.directory }
            return [InfoGroup(title: "Archive", rows: [
                InfoRow(label: "Contains", value: AppModel.count(files.count, "file") + ", " + AppModel.count(members.count - files.count, "folder")),
                InfoRow(label: "Expanded size", value: ByteCountFormatter.string(fromByteCount: files.reduce(Int64(0)) { $0 + $1.size }, countStyle: .file))
            ])]
        } catch is CancellationError { throw CancellationError() }
        catch { return [InfoGroup(title: "Archive", rows: [InfoRow(label: "Contents", value: FileJob.message(error))])] }
    }
    private static func text(_ file: OpenFile) async throws -> [InfoGroup] {
        guard file.entry.size <= 8 * 1_048_576 else { return [] }
        let counts: (lines: Int, words: Int, characters: Int)? = try await BackgroundWork.run {
            let data = try file.data(limit: 8 * 1_048_576)
            guard let text = String(data: data, encoding: .utf8) else { return nil }
            var words = 0
            text.enumerateSubstrings(in: text.startIndex..., options: [.byWords, .substringNotRequired]) { _, _, _, _ in words += 1 }
            let lines = text.isEmpty ? 0 : text.reduce(into: 1) { if $1 == "\n" { $0 += 1 } }
            return (lines, words, text.count)
        }
        guard let counts else { return [] }
        return [InfoGroup(title: "Text", rows: [
            InfoRow(label: "Lines", value: counts.lines.formatted()), InfoRow(label: "Words", value: counts.words.formatted()),
            InfoRow(label: "Characters", value: counts.characters.formatted())
        ])]
    }
}
