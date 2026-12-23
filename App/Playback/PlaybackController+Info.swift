import AVFoundation
import FileManagerCore

/// Chapters, and what the information panel says about a file.
extension PlaybackController {
    // MARK: Chapters

    /// Which chapter the time shown is in, looked up again only when it leaves the last one.
    func updateChapter() {
        guard !chapters.isEmpty else { return }
        let time = seconds
        if chapterRange?.contains(time) == true { return }
        let index = chapters.lastIndex { $0.start <= time + 0.001 }
        let from = index.map { chapters[$0].start } ?? 0
        let next = chapters.first { $0.start > time + 0.001 }?.start ?? .infinity
        chapterRange = from < next ? min(from, time)..<next : nil
        assign(\.chapter, index)
    }
    /// The next chapter, or the start of this one (just after its start: the one before).
    func skipChapter(_ direction: Int) {
        guard !chapters.isEmpty else { return }
        let time = seconds
        let target = direction > 0 ? chapters.first { $0.start > time + 0.05 }?.start : (chapters.last { $0.start < time - 3 }?.start ?? 0)
        if let target { go(to: target) }
    }

    func nativeChapters(_ asset: AVAsset) async -> [MediaChapter] {
        guard let groups = try? await asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: Locale.preferredLanguages) else { return [] }
        var result: [MediaChapter] = []
        for group in groups.prefix(500) {
            let start = group.timeRange.start.seconds
            guard start.isFinite else { continue }
            let item = AVMetadataItem.metadataItems(from: group.items, filteredByIdentifier: .commonIdentifierTitle).first
            let title = (try? await item?.load(.stringValue)) ?? nil
            result.append(MediaChapter(start: start, title: title ?? ""))
        }
        return result
    }

    func baseInfo(decoder: String) -> [MediaInfoRow] {
        var rows = [MediaInfoRow(label: "Name", value: file.entry.name), MediaInfoRow(label: "Decoder", value: decoder + (streamed ? " · saved stream" : ""))]
        if file.entry.size > 0 { rows.append(MediaInfoRow(label: "Size", value: ByteCountFormatter.string(fromByteCount: file.entry.size, countStyle: .file))) }
        if duration > 0 { rows.append(MediaInfoRow(label: "Duration", value: Duration.seconds(duration).formatted(.time(pattern: duration >= 3600 ? .hourMinuteSecond : .minuteSecond)))) }
        return rows
    }

    func nativeInfo(_ asset: AVAsset) async -> [MediaInfoRow] {
        var rows = baseInfo(decoder: "Apple")
        if let video = try? await asset.loadTracks(withMediaType: .video).first {
            let size = (try? await video.load(.naturalSize)) ?? .zero
            let fps = (try? await video.load(.nominalFrameRate)) ?? 0
            let codec = (try? await video.load(.formatDescriptions))?.first.map { Self.fourCC(CMFormatDescriptionGetMediaSubType($0)) } ?? "?"
            let hdr = (try? await video.load(.mediaCharacteristics))?.contains(.containsHDRVideo) == true
            var text = "\(codec) · \(Int(size.width))×\(Int(size.height))"
            if fps > 0, !Task.isCancelled { text += String(format: " · %.3g fps", fps); frameRate = Double(fps) }
            if hdr { text += " · HDR" }
            rows.append(MediaInfoRow(label: "Video", value: text))
            if let rate = try? await video.load(.estimatedDataRate), rate > 0 { rows.append(MediaInfoRow(label: "Video bit rate", value: Self.bitrate(Double(rate)))) }
        }
        for audio in ((try? await asset.loadTracks(withMediaType: .audio)) ?? []).prefix(4) {
            guard let description = (try? await audio.load(.formatDescriptions))?.first else { continue }
            var text = Self.fourCC(CMFormatDescriptionGetMediaSubType(description))
            if let basic = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee {
                text += " · \(basic.mChannelsPerFrame) ch · " + String(format: "%.1f kHz", basic.mSampleRate / 1000)
            }
            rows.append(MediaInfoRow(label: "Audio", value: text))
        }
        return rows
    }

    static func fourCC(_ code: UInt32) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }
        guard bytes.allSatisfy({ (32...126).contains($0) }) else { return "0x" + String(code, radix: 16) }
        return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
    }

    static func bitrate(_ bitsPerSecond: Double) -> String {
        bitsPerSecond >= 1_000_000 ? String(format: "%.1f Mb/s", bitsPerSecond / 1_000_000) : String(format: "%.0f kb/s", bitsPerSecond / 1000)
    }

    static func title(_ option: AVMediaSelectionOption, index: Int) -> String {
        var title = option.displayName
        if title.isEmpty { title = option.locale.flatMap { Locale.current.localizedString(forIdentifier: $0.identifier) } ?? "Track \(index + 1)" }
        if option.hasMediaCharacteristic(.describesMusicAndSoundForAccessibility) { title += " (SDH)" }
        return title
    }
}
