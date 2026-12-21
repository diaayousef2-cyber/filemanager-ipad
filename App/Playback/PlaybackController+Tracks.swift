import SwiftUI
import AVFoundation
import VLCKit
import FileManagerCore

/// Subtitles (embedded and external files beside the video), audio tracks, chapters and the
/// file information panel. External subtitles are read into memory and rendered by the app
/// with one style for both decoders; nothing is written to disk.
extension PlaybackController {
    static let subtitleExtensions: Set<String> = ["srt", "vtt", "webvtt", "ass", "ssa"]

    func loadTracks() {
        guard player != nil, let item = currentItem, let asset else { return }
        // What the copy playing selected, when it is the file itself (a loop's timeline is not).
        let selection = item.asset === asset ? item.currentMediaSelection : nil
        let legible = AVPlayerItemLegibleOutput(mediaSubtypesForNativeRepresentation: [])
        let relay = LegibleRelay(owner: self)
        legible.setDelegate(relay, queue: .main)
        legible.suppressesPlayerRendering = true
        item.add(legible)
        self.legible = legible; legibleRelay = relay
        subtitleTask?.cancel()
        subtitleTask = Task { [weak self] in
            guard let self else { return }
            var subtitles = [TrackChoice(id: "off", title: "Off")], audio: [TrackChoice] = []
            if let group = try? await asset.loadMediaSelectionGroup(for: .legible) {
                guard !Task.isCancelled, !self.stopped, !self.usingVLC else { return }
                for (index, option) in group.options.enumerated() where !option.hasMediaCharacteristic(.containsOnlyForcedSubtitles) {
                    subtitles.append(TrackChoice(id: "embedded:\(index)", title: Self.title(option, index: index)))
                }
                if !self.subtitleChoice.hasPrefix("external:"), let selected = self.selections[.legible]?.option ?? selection?.selectedMediaOption(in: group), let index = group.options.firstIndex(of: selected) { self.subtitleChoice = "embedded:\(index)" }
            }
            if let group = try? await asset.loadMediaSelectionGroup(for: .audible) {
                guard !Task.isCancelled, !self.stopped, !self.usingVLC else { return }
                for (index, option) in group.options.enumerated() { audio.append(TrackChoice(id: "audio:\(index)", title: Self.title(option, index: index))) }
                if let selected = self.selections[.audible]?.option ?? selection?.selectedMediaOption(in: group) ?? group.defaultOption, let index = group.options.firstIndex(of: selected) { self.audioChoice = "audio:\(index)" }
            }
            let external = await self.externalSubtitleFiles()
            guard !Task.isCancelled, !self.stopped else { return }
            self.subtitleChoices = subtitles + external
            self.audioChoices = audio.count > 1 ? audio : []
            let chapters = await self.nativeChapters(asset)
            guard !Task.isCancelled, !self.stopped, !self.usingVLC else { return }
            self.chapters = chapters
            let info = await self.nativeInfo(asset)
            guard !Task.isCancelled, !self.stopped, !self.usingVLC else { return }
            self.info = info
        }
    }

    func loadVLCTracks() {
        guard let vlc, !stopped else { return }
        var subtitles = [TrackChoice(id: "off", title: "Off")]
        for (index, track) in vlc.textTracks.enumerated() {
            subtitles.append(TrackChoice(id: "vlc:\(index)", title: track.trackName.isEmpty ? "Track \(index + 1)" : track.trackName))
            if track.isSelected, !subtitleChoice.hasPrefix("external:") { subtitleChoice = "vlc:\(index)" }
        }
        var audio: [TrackChoice] = []
        for (index, track) in vlc.audioTracks.enumerated() {
            audio.append(TrackChoice(id: "audio:\(index)", title: track.trackName.isEmpty ? "Track \(index + 1)" : track.trackName))
            if track.isSelected { audioChoice = "audio:\(index)" }
        }
        audioChoices = audio.count > 1 ? audio : []
        chapters = vlc.chapterDescriptions(ofTitle: vlc.currentTitleIndex).compactMap { chapter in
            guard let start = chapter.timeOffset.value?.doubleValue else { return nil }
            return MediaChapter(start: start / 1000, title: chapter.name ?? "")
        }
        var rows = baseInfo(decoder: "VLC")
        for track in vlc.media?.tracksInformation ?? [] {
            if let video = track.video {
                if video.frameRateDenominator > 0, video.frameRate > 0 { frameRate = Double(video.frameRate) / Double(video.frameRateDenominator) }
                rows.append(MediaInfoRow(label: "Video", value: "\(Self.fourCC(track.fourcc)) · \(video.width)×\(video.height)" + (video.frameRateDenominator > 0 ? String(format: " · %.3g fps", Double(video.frameRate) / Double(video.frameRateDenominator)) : "")))
            } else if let audioTrack = track.audio {
                rows.append(MediaInfoRow(label: "Audio", value: "\(Self.fourCC(track.fourcc)) · \(audioTrack.channelsNumber) ch · \(audioTrack.rate / 1000) kHz"))
            }
            if track.bitrate > 0 { rows.append(MediaInfoRow(label: "Bit rate", value: Self.bitrate(Double(track.bitrate)))) }
        }
        info = rows
        let base = subtitleChoices.filter { $0.id.hasPrefix("external:") }
        subtitleChoices = subtitles + base
        if subtitleTask == nil {
            subtitleTask = Task { [weak self] in
                guard let self else { return }
                let external = await self.externalSubtitleFiles()
                guard !Task.isCancelled, !self.stopped else { return }
                self.subtitleChoices = self.subtitleChoices.filter { !$0.id.hasPrefix("external:") } + external
            }
        }
    }

    /// VLC's track lists go when VLC does; Apple's decoder reads its own.
    func loadVLCTracksReset() {
        subtitleChoices = subtitleChoices.filter { $0.id == "off" || $0.id.hasPrefix("external:") }
        if subtitleChoice.hasPrefix("vlc:") { subtitleChoice = "off"; subtitleText = nil }
        audioChoices = []; chapters = []
    }

    func teardownTracks() {
        if let legible, let item = currentItem, item.outputs.contains(legible) { item.remove(legible) }
        legible = nil; legibleRelay = nil; subtitleTask?.cancel(); subtitleTask = nil
    }

    // MARK: Choosing

    func selectSubtitle(_ id: String) {
        guard !stopped else { return }
        subtitleChoice = id; subtitleText = nil
        externalSubtitles = nil
        externalTask?.cancel(); externalTask = nil
        if vlc != nil {
            // The player waiting at a loop's start shows the same subtitles when it takes over.
            for player in vlcPlayers {
                if id.hasPrefix("vlc:"), let index = Int(id.dropFirst(4)), player.textTracks.indices.contains(index) { player.textTracks[index].isSelectedExclusively = true }
                else { player.deselectAllTextTracks() }
            }
        } else if currentItem != nil, let asset {
            Task {
                guard let group = try? await asset.loadMediaSelectionGroup(for: .legible), !self.stopped, !self.usingVLC, self.subtitleChoice == id else { return }
                let option = id.hasPrefix("embedded:") ? Int(id.dropFirst(9)).flatMap { group.options.indices.contains($0) ? group.options[$0] : nil } : nil
                self.applySelection(option, in: group, for: .legible)
            }
        }
        if id.hasPrefix("external:") { loadExternal(String(id.dropFirst(9))) }
    }

    func selectAudio(_ id: String) {
        guard !stopped, id.hasPrefix("audio:"), let index = Int(id.dropFirst(6)) else { return }
        audioChoice = id
        if vlc != nil { for player in vlcPlayers where player.audioTracks.indices.contains(index) { player.audioTracks[index].isSelectedExclusively = true } }
        else if currentItem != nil, let asset {
            Task {
                guard let group = try? await asset.loadMediaSelectionGroup(for: .audible), group.options.indices.contains(index), !self.stopped, !self.usingVLC, self.audioChoice == id else { return }
                self.applySelection(group.options[index], in: group, for: .audible)
            }
        }
    }

    /// A loop's waiting VLC player takes the tracks and subtitle timing chosen on the one in front.
    func applyVLCChoices(_ player: VLCMediaPlayer) {
        if audioChoice.hasPrefix("audio:"), let index = Int(audioChoice.dropFirst(6)), player.audioTracks.indices.contains(index) { player.audioTracks[index].isSelectedExclusively = true }
        if subtitleChoice.hasPrefix("vlc:"), let index = Int(subtitleChoice.dropFirst(4)), player.textTracks.indices.contains(index) { player.textTracks[index].isSelectedExclusively = true }
        else if subtitleChoice == "off" || subtitleChoice.hasPrefix("external:") { player.deselectAllTextTracks() }
        if subtitleDelay != 0 { player.currentVideoSubTitleDelay = Int(subtitleDelay * 1_000_000) }
    }

    /// External subtitles shift with the delay; VLC applies it to its own tracks too.
    func setSubtitleDelay(_ value: Double) {
        subtitleDelay = min(30, max(-30, value.isFinite ? value : 0))
        for player in vlcPlayers { player.currentVideoSubTitleDelay = Int(subtitleDelay * 1_000_000) }
        updateSubtitle()
    }

    func updateSubtitle() {
        guard let track = externalSubtitles, subtitleChoice.hasPrefix("external:") else { return }
        let time = seconds - subtitleDelay
        if time.isFinite, externalSubtitleWindow?.contains(time) == true { return }
        let display = track.display(at: time)
        externalSubtitleWindow = time.isFinite && display.until > time ? time..<display.until : nil
        if display.text != subtitleText { subtitleText = display.text }
    }

    fileprivate func embedded(_ text: String?) {
        guard subtitleChoice.hasPrefix("embedded:") else { return }
        if text != subtitleText { subtitleText = text }
    }

    // MARK: External files

    /// Subtitle files beside the media whose name starts with the media's name:
    /// `Film.srt`, `Film.en.srt`, `Film (Arabic).ass`.
    func externalSubtitleFiles() async -> [TrackChoice] {
        let stem = (file.entry.name as NSString).deletingPathExtension.lowercased()
        let stream = streamed
        func matches(_ name: String) -> Bool {
            let ext = (name as NSString).pathExtension.lowercased()
            guard Self.subtitleExtensions.contains(ext) else { return false }
            // A saved stream's playlist is named Play.m3u8: any subtitle in its folder belongs to it.
            return stream || (name as NSString).deletingPathExtension.lowercased().hasPrefix(stem)
        }
        func title(_ name: String) -> String {
            let base = (name as NSString).deletingPathExtension
            let extra = base.count > stem.count && base.lowercased().hasPrefix(stem) ? String(base.dropFirst(stem.count)).trimmingCharacters(in: CharacterSet(charactersIn: " ._-()[]")) : ""
            let language = Locale.current.localizedString(forLanguageCode: extra).map { $0.capitalized }
            return (language ?? (extra.isEmpty ? base : extra)) + " · " + (name as NSString).pathExtension.uppercased()
        }
        var names: [String] = []
        if let url = file.url, url.isFileURL {
            let folder = url.deletingLastPathComponent()
            names = (try? await BackgroundWork.run { try FileManager.default.contentsOfDirectory(atPath: folder.path) }) ?? []
        } else if let id = file.entry.vaultID, let item = try? await vault.item(id), let siblings = try? await vault.list(parent: item.parent) {
            names = siblings.filter { !$0.folder }.map(\.name)
        }
        return names.filter(matches).sorted { $0.localizedStandardCompare($1) == .orderedAscending }.prefix(32).map { TrackChoice(id: "external:" + $0, title: title($0)) }
    }

    private func loadExternal(_ name: String) {
        let format = SubtitleFormat.from(extension: (name as NSString).pathExtension) ?? .srt
        externalTask = Task { [weak self] in
            guard let self else { return }
            do {
                let data: Data
                if let url = file.url, url.isFileURL {
                    let source = try PathPolicy.child(name, of: url.deletingLastPathComponent())
                    data = try await BackgroundWork.run { try BoundedIO.read(source, limit: SubtitleTrack.inputLimit) }
                } else if let id = file.entry.vaultID {
                    let item = try await vault.item(id)
                    guard let sibling = try await vault.list(parent: item.parent).first(where: { $0.name == name && !$0.folder }) else { throw FMError.invalidPath }
                    let reader = try await vault.reader(for: sibling.id)
                    defer { Task { await self.vault.release(reader) } }
                    data = try await BackgroundWork.run { try reader.all(limit: SubtitleTrack.inputLimit) }
                } else { throw FMError.invalidPath }
                let track = try await BackgroundWork.run {
                    guard let text = SubtitleText.decode(data) else { throw FMError.unsupported("This subtitle file uses a text encoding the app cannot read.") }
                    return try SubtitleTrack.parse(text, format: format)
                }
                try Task.checkCancellation(); guard !stopped, subtitleChoice == "external:" + name else { return }
                guard !track.cues.isEmpty else { throw FMError.unsupported("No subtitles were found in “\(name)”.") }
                externalSubtitles = track; updateSubtitle()
            } catch is CancellationError {} catch {
                guard !Task.isCancelled, !stopped, subtitleChoice == "external:" + name else { return }
                self.error = error.localizedDescription; subtitleChoice = "off"
            }
        }
    }

    // MARK: Chapters and information

    private func nativeChapters(_ asset: AVAsset) async -> [MediaChapter] {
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

    private func baseInfo(decoder: String) -> [MediaInfoRow] {
        var rows = [MediaInfoRow(label: "Name", value: file.entry.name), MediaInfoRow(label: "Decoder", value: decoder + (streamed ? " · saved stream" : ""))]
        if file.entry.size > 0 { rows.append(MediaInfoRow(label: "Size", value: ByteCountFormatter.string(fromByteCount: file.entry.size, countStyle: .file))) }
        if duration > 0 { rows.append(MediaInfoRow(label: "Duration", value: Duration.seconds(duration).formatted(.time(pattern: duration >= 3600 ? .hourMinuteSecond : .minuteSecond)))) }
        return rows
    }

    private func nativeInfo(_ asset: AVAsset) async -> [MediaInfoRow] {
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

/// Embedded subtitle text from AVFoundation, drawn by the app's own overlay.
final class LegibleRelay: NSObject, AVPlayerItemLegibleOutputPushDelegate, @unchecked Sendable {
    weak var owner: PlaybackController?
    init(owner: PlaybackController) { self.owner = owner }
    func legibleOutput(_ output: AVPlayerItemLegibleOutput, didOutputAttributedStrings strings: [NSAttributedString], nativeSampleBuffers nativeSamples: [Any], forItemTime itemTime: CMTime) {
        let text = strings.map(\.string).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        onMain { [weak self] in self?.owner?.embedded(text.isEmpty ? nil : text) }
    }
}

/// Subtitle files come in many encodings: UTF-8 and UTF-16 first, then the likeliest of
/// the common Arabic and Western legacy encodings.
enum SubtitleText {
    static func decode(_ data: Data) -> String? {
        if data.starts(with: [0xEF, 0xBB, 0xBF]) || data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            return String(data: data, encoding: data.starts(with: [0xEF, 0xBB, 0xBF]) ? .utf8 : .utf16)
        }
        if let text = String(data: data, encoding: .utf8) { return text }
        let arabic = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.windowsArabic.rawValue)))
        var converted: NSString?
        var lossy: ObjCBool = false
        let suggested = [arabic, .windowsCP1252, .isoLatin1].map { NSNumber(value: $0.rawValue) }
        let found = NSString.stringEncoding(for: data, encodingOptions: [.suggestedEncodingsKey: suggested, .useOnlySuggestedEncodingsKey: true, .allowLossyKey: false],
                                            convertedString: &converted, usedLossyConversion: &lossy)
        if found != 0, let converted { return converted as String }
        return String(data: data, encoding: .isoLatin1)
    }
}
