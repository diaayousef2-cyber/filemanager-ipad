import SwiftUI
import AVFoundation
import ImageIO
import CoreGraphics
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
            guard let source = file.imageSource(), CGImageSourceGetCount(source) > 0 else { return [] }
            var properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] ?? [:]
            properties["FrameCount"] = CGImageSourceGetCount(source)
            return imageGroups(properties)
        }
    }
    static func imageGroups(_ properties: [String: Any]) -> [InfoGroup] {
        var picture: [InfoRow] = []
        if let width = properties[kCGImagePropertyPixelWidth as String] as? Int, let height = properties[kCGImagePropertyPixelHeight as String] as? Int, width > 0, height > 0 {
            picture.append(InfoRow(label: "Dimensions", value: "\(width) × \(height)"))
            let megapixels = Double(width) * Double(height) / 1_000_000
            if megapixels >= 0.1 { picture.append(InfoRow(label: "Resolution", value: megapixels.formatted(.number.precision(.fractionLength(1))) + " MP")) }
        }
        if let frames = properties["FrameCount"] as? Int, frames > 1 { picture.append(InfoRow(label: "Frames", value: String(frames))) }
        if let model = properties[kCGImagePropertyColorModel as String] as? String { picture.append(InfoRow(label: "Color", value: model + ((properties[kCGImagePropertyDepth as String] as? Int).map { ", \($0)-bit" } ?? ""))) }
        if let profile = properties[kCGImagePropertyProfileName as String] as? String { picture.append(InfoRow(label: "Profile", value: profile)) }
        if let dpi = properties[kCGImagePropertyDPIWidth as String] as? Double, dpi > 0, let rounded = Int(exactly: dpi.rounded()) { picture.append(InfoRow(label: "Density", value: "\(rounded) dpi")) }

        var camera: [InfoRow] = []
        let tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any] ?? [:]
        let exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        let make = (tiff[kCGImagePropertyTIFFMake as String] as? String)?.trimmingCharacters(in: .whitespaces)
        let model = (tiff[kCGImagePropertyTIFFModel as String] as? String)?.trimmingCharacters(in: .whitespaces)
        if let model { camera.append(InfoRow(label: "Camera", value: make.map { model.hasPrefix($0) ? model : $0 + " " + model } ?? model)) }
        if let lens = exif[kCGImagePropertyExifLensModel as String] as? String { camera.append(InfoRow(label: "Lens", value: lens)) }
        var exposure: [String] = []
        if let focal = exif[kCGImagePropertyExifFocalLength as String] as? Double, focal.isFinite, focal > 0 { exposure.append(focal.formatted(.number.precision(.fractionLength(0...1))) + " mm") }
        if let aperture = exif[kCGImagePropertyExifFNumber as String] as? Double, aperture.isFinite, aperture > 0 { exposure.append("ƒ/" + aperture.formatted(.number.precision(.fractionLength(0...1)))) }
        if let time = exif[kCGImagePropertyExifExposureTime as String] as? Double, time.isFinite, time > 0 { exposure.append(shutter(time)) }
        if let iso = (exif[kCGImagePropertyExifISOSpeedRatings as String] as? [Int])?.first { exposure.append("ISO \(iso)") }
        if !exposure.isEmpty { camera.append(InfoRow(label: "Exposure", value: exposure.joined(separator: "  "))) }
        if let taken = exif[kCGImagePropertyExifDateTimeOriginal as String] as? String { camera.append(InfoRow(label: "Taken", value: exifDate(taken) ?? taken)) }
        if let software = tiff[kCGImagePropertyTIFFSoftware as String] as? String { camera.append(InfoRow(label: "Software", value: software)) }

        var place: [InfoRow] = []
        if let gps = properties[kCGImagePropertyGPSDictionary as String] as? [String: Any],
           let latitude = gps[kCGImagePropertyGPSLatitude as String] as? Double, let longitude = gps[kCGImagePropertyGPSLongitude as String] as? Double, abs(latitude) <= 90, abs(longitude) <= 180 {
            func positive(_ reference: String?, plus: String, minus: String, value: Double) -> Bool {
                switch reference?.uppercased() { case plus: return true; case minus: return false; default: return value >= 0 }
            }
            let north = positive(gps[kCGImagePropertyGPSLatitudeRef as String] as? String, plus: "N", minus: "S", value: latitude)
            let east = positive(gps[kCGImagePropertyGPSLongitudeRef as String] as? String, plus: "E", minus: "W", value: longitude)
            place.append(InfoRow(label: "Coordinates", value: coordinate(latitude, positive: north, letters: ("N", "S")) + ", " + coordinate(longitude, positive: east, letters: ("E", "W"))))
            if let altitude = gps[kCGImagePropertyGPSAltitude as String] as? Double {
                let signed = (gps[kCGImagePropertyGPSAltitudeRef as String] as? NSNumber)?.intValue == 1 ? -abs(altitude) : altitude
                if let rounded = Int(exactly: signed.rounded()) { place.append(InfoRow(label: "Altitude", value: "\(rounded) m")) }
            }
        }
        return [InfoGroup(title: "Picture", rows: picture), InfoGroup(title: "Camera", rows: camera), InfoGroup(title: "Location", rows: place)].filter { !$0.rows.isEmpty }
    }
    /// "1/250 s" for short exposures, "2.5 s" for long ones.
    static func shutter(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "Unknown" }
        if seconds >= 0.5 { return seconds.formatted(.number.precision(.fractionLength(0...1))) + " s" }
        if let reciprocal = Int(exactly: (1 / seconds).rounded()) { return "1/\(reciprocal) s" }
        return seconds.formatted(.number.notation(.scientific).precision(.significantDigits(1...3))) + " s"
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
        if let reader = file.reader, let made = EncryptedAssetLoader(reader: reader, name: file.entry.name, sourceID: file.id) { loader = made; asset = made.asset }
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
            if let (size, transform) = try? await track.load(.naturalSize, .preferredTransform) {
                let bounds = CGRect(origin: .zero, size: size).applying(transform).standardized
                if let width = Int(exactly: bounds.width.rounded()), let height = Int(exactly: bounds.height.rounded()), width > 0, height > 0 {
                    rows.append(InfoRow(label: "Dimensions", value: "\(width) × \(height)"))
                }
            }
            if let rate = try? await track.load(.nominalFrameRate), rate.isFinite, rate > 0 { rows.append(InfoRow(label: "Frame rate", value: Double(rate).formatted(.number.precision(.fractionLength(0...2))) + " fps")) }
            if let codec = await codecName(track) { rows.append(InfoRow(label: "Codec", value: codec)) }
            if let bits = try? await track.load(.estimatedDataRate), bits.isFinite, bits > 0 { rows.append(InfoRow(label: "Bit rate", value: bitrate(Double(bits)))) }
            groups.append(InfoGroup(title: "Video", rows: rows))
        }
        if let track = try? await asset.loadTracks(withMediaType: .audio).first {
            var rows: [InfoRow] = []
            if let codec = await codecName(track) { rows.append(InfoRow(label: "Codec", value: codec)) }
            if let formats = try? await track.load(.formatDescriptions), let format = formats.first,
               let basic = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee {
                if basic.mChannelsPerFrame > 0 { rows.append(InfoRow(label: "Channels", value: channels(Int(basic.mChannelsPerFrame)))) }
                if basic.mSampleRate.isFinite, basic.mSampleRate > 0 { rows.append(InfoRow(label: "Sample rate", value: (basic.mSampleRate / 1000).formatted(.number.precision(.fractionLength(0...1))) + " kHz")) }
            }
            if let bits = try? await track.load(.estimatedDataRate), bits.isFinite, bits > 0 { rows.append(InfoRow(label: "Bit rate", value: bitrate(Double(bits)))) }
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
        guard bitsPerSecond.isFinite, bitsPerSecond >= 0 else { return "Unknown" }
        return bitsPerSecond >= 1_000_000 ? (bitsPerSecond / 1_000_000).formatted(.number.precision(.fractionLength(1))) + " Mbit/s"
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

    static func pdf(_ file: OpenFile) async throws -> [InfoGroup] {
        try await BackgroundWork.run {
            try Task.checkCancellation()
            // Reading a page count or title does not justify loading the entire
            // encrypted PDF; use the same seekable provider as its thumbnail.
            guard let provider = file.seekableProvider(), let document = CGPDFDocument(provider) else { return [] }
            var rows: [InfoRow] = []
            if !document.isEncrypted || document.isUnlocked {
                rows.append(InfoRow(label: "Pages", value: String(document.numberOfPages)))
                if let info = document.info {
                    func field(_ key: String) -> CGPDFStringRef? {
                        var result: CGPDFStringRef?
                        return CGPDFDictionaryGetString(info, key, &result) ? result : nil
                    }
                    for (key, label) in [("Title", "Title"), ("Author", "Author"), ("Creator", "Created with"), ("Producer", "Producer")] {
                        if let raw = field(key), let string = CGPDFStringCopyTextString(raw) {
                            let value = (string as String).trimmingCharacters(in: .whitespacesAndNewlines)
                            if !value.isEmpty { rows.append(InfoRow(label: label, value: value)) }
                        }
                    }
                    if let raw = field("CreationDate"), let created = CGPDFStringCopyDate(raw) {
                        rows.append(InfoRow(label: "Written", value: (created as Date).formatted(date: .abbreviated, time: .shortened)))
                    }
                }
            }
            var major: Int32 = 0, minor: Int32 = 0
            document.getVersion(majorVersion: &major, minorVersion: &minor)
            rows.append(InfoRow(label: "Version", value: "PDF \(major).\(minor)"))
            if document.isEncrypted { rows.append(InfoRow(label: "Protection", value: document.isUnlocked ? "Encrypted" : "Password required")) }
            try Task.checkCancellation()
            return [InfoGroup(title: "Document", rows: rows)]
        }
    }
    private static func archive(_ file: OpenFile) async throws -> [InfoGroup] {
        guard let url = file.url else { return [InfoGroup(title: "Archive", rows: [InfoRow(label: "Contents", value: "Extract to see the contents")])] }
        do {
            return try await BackgroundWork.run {
                let members = try ArchiveEngine.walk(url: url)
                var files = 0, bytes: Int64 = 0
                for member in members where !member.directory {
                    try Task.checkCancellation()
                    let size = bytes.addingReportingOverflow(member.size)
                    guard member.size >= 0, !size.overflow else { throw FMError.tooLarge }
                    files += 1; bytes = size.partialValue
                }
                return [InfoGroup(title: "Archive", rows: [
                    InfoRow(label: "Contains", value: AppModel.count(files, "file") + ", " + AppModel.count(members.count - files, "folder")),
                    InfoRow(label: "Expanded size", value: ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                ])]
            }
        } catch is CancellationError { throw CancellationError() }
        catch { return [InfoGroup(title: "Archive", rows: [InfoRow(label: "Contents", value: FileJob.message(error))])] }
    }
    /// Swift treats Windows CRLF as one grapheme, so comparing characters
    /// only with LF missed entire Windows files. Count both totals in one pass.
    static func textShape(_ text: String) throws -> (lines: Int, characters: Int) {
        var lines = text.isEmpty ? 0 : 1, characters = 0
        for character in text {
            if characters & 4095 == 0 { try Task.checkCancellation() }
            if character.isNewline { lines += 1 }
            characters += 1
        }
        return (lines, characters)
    }

    private static func text(_ file: OpenFile) async throws -> [InfoGroup] {
        guard file.entry.size <= 8 * 1_048_576 else { return [] }
        let counts: (lines: Int, words: Int, characters: Int)? = try await BackgroundWork.run {
            let data = try file.data(limit: 8 * 1_048_576)
            guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16) else { return nil }
            var words = 0
            text.enumerateSubstrings(in: text.startIndex..., options: [.byWords, .substringNotRequired]) { _, _, _, stop in
                if Task.isCancelled { stop = true } else { words += 1 }
            }
            try Task.checkCancellation()
            let counts = try textShape(text)
            return (counts.lines, words, counts.characters)
        }
        guard let counts else { return [] }
        return [InfoGroup(title: "Text", rows: [
            InfoRow(label: "Lines", value: counts.lines.formatted()), InfoRow(label: "Words", value: counts.words.formatted()),
            InfoRow(label: "Characters", value: counts.characters.formatted())
        ])]
    }
}
