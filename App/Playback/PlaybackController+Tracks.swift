import SwiftUI
import AVFoundation
import VLCKit
import FileManagerCore

/// Subtitles (embedded, and files beside the video), lyrics beside a song, audio tracks and chapters.
/// External files are read into memory and rendered by the app with one style for both decoders;
/// nothing is written to disk.
extension PlaybackController {
    func loadTracks() {
        guard !preview, player != nil, let item = currentItem, let asset else { return }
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
            self.assign(\.subtitleChoices, subtitles + external)
            self.assign(\.audioChoices, audio.count > 1 ? audio : [])
            self.applyRememberedTracks()
            let chapters = await self.nativeChapters(asset)
            guard !Task.isCancelled, !self.stopped, !self.usingVLC else { return }
            self.assign(\.chapters, chapters); self.updateChapter()
            let info = await self.nativeInfo(asset)
            guard !Task.isCancelled, !self.stopped, !self.usingVLC else { return }
            self.info = info
        }
    }

    func loadVLCTracks() {
        guard let vlc, !stopped else { return }
        if let video = vlc.media?.tracksInformation.lazy.compactMap(\.video).first, video.frameRateDenominator > 0, video.frameRate > 0 {
            assign(\.frameRate, Double(video.frameRate) / Double(video.frameRateDenominator))
        }
        guard !preview else { return }
        var subtitles = [TrackChoice(id: "off", title: "Off")]
        for (index, track) in vlc.textTracks.enumerated() {
            subtitles.append(TrackChoice(id: "vlc:\(index)", title: track.trackName.isEmpty ? "Track \(index + 1)" : track.trackName))
            if track.isSelected, !subtitleChoice.hasPrefix("external:") { assign(\.subtitleChoice, "vlc:\(index)") }
        }
        var audio: [TrackChoice] = []
        for (index, track) in vlc.audioTracks.enumerated() {
            audio.append(TrackChoice(id: "audio:\(index)", title: track.trackName.isEmpty ? "Track \(index + 1)" : track.trackName))
            if track.isSelected { assign(\.audioChoice, "audio:\(index)") }
        }
        assign(\.audioChoices, audio.count > 1 ? audio : [])
        assign(\.chapters, vlc.chapterDescriptions(ofTitle: vlc.currentTitleIndex).compactMap { chapter in
            guard let start = chapter.timeOffset.value?.doubleValue else { return nil }
            return MediaChapter(start: start / 1000, title: chapter.name ?? "")
        })
        updateChapter()
        var rows = baseInfo(decoder: "VLC")
        for track in vlc.media?.tracksInformation ?? [] {
            if let video = track.video {
                rows.append(MediaInfoRow(label: "Video", value: "\(Self.fourCC(track.fourcc)) · \(video.width)×\(video.height)" + (video.frameRateDenominator > 0 ? String(format: " · %.3g fps", Double(video.frameRate) / Double(video.frameRateDenominator)) : "")))
            } else if let audioTrack = track.audio {
                rows.append(MediaInfoRow(label: "Audio", value: "\(Self.fourCC(track.fourcc)) · \(audioTrack.channelsNumber) ch · \(audioTrack.rate / 1000) kHz"))
            }
            if track.bitrate > 0 { rows.append(MediaInfoRow(label: "Bit rate", value: Self.bitrate(Double(track.bitrate)))) }
        }
        assign(\.info, rows)
        assign(\.subtitleChoices, subtitles + subtitleChoices.filter { $0.id.hasPrefix("external:") })
        if subtitleTask != nil { applyRememberedTracks() } else {
            subtitleTask = Task { [weak self] in
                guard let self else { return }
                let external = await self.externalSubtitleFiles()
                guard !Task.isCancelled, !self.stopped else { return }
                self.assign(\.subtitleChoices, self.subtitleChoices.filter { !$0.id.hasPrefix("external:") } + external)
                self.applyRememberedTracks()
            }
        }
    }

    /// Some tracks show up only once VLC has read a little of the file: looked at once more.
    func rescanVLCTracks() {
        retrack?.cancel()
        retrack = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard let self, !Task.isCancelled, !self.stopped, self.vlc != nil else { return }
            self.loadVLCTracks()
        }
    }

    /// VLC's track lists go when VLC does; Apple's decoder reads its own.
    func forgetVLCTracks() {
        subtitleChoices = subtitleChoices.filter { $0.id == "off" || $0.id.hasPrefix("external:") }
        if subtitleChoice.hasPrefix("vlc:") { subtitleChoice = "off"; subtitleText = nil }
        assign(\.audioChoices, []); assign(\.chapters, []); assign(\.chapter, nil)
    }

    func teardownTracks() {
        if let legible, let item = currentItem, item.outputs.contains(legible) { item.remove(legible) }
        legible = nil; legibleRelay = nil; subtitleTask?.cancel(); subtitleTask = nil
    }

    // MARK: Choosing

    func selectSubtitle(_ id: String, user: Bool = true) {
        guard !stopped else { return }
        if user { rememberChoices(subtitle: id) }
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

    func selectAudio(_ id: String, user: Bool = true) {
        guard !stopped, id.hasPrefix("audio:"), let index = Int(id.dropFirst(6)) else { return }
        if user { rememberChoices(audio: id) }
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
        // Only what differs: choosing a track again interrupts the picture that is ready.
        let audio = player.audioTracks, text = player.textTracks
        if audioChoice.hasPrefix("audio:"), let index = Int(audioChoice.dropFirst(6)), audio.indices.contains(index), !audio[index].isSelected { audio[index].isSelectedExclusively = true }
        if subtitleChoice.hasPrefix("vlc:"), let index = Int(subtitleChoice.dropFirst(4)), text.indices.contains(index) { if !text[index].isSelected { text[index].isSelectedExclusively = true } }
        else if text.contains(where: \.isSelected) { player.deselectAllTextTracks() }
        if subtitleDelay != 0 { player.currentVideoSubTitleDelay = Int(subtitleDelay * 1_000_000) }
    }

    /// External subtitles shift with the delay; VLC applies it to its own tracks too.
    func setSubtitleDelay(_ value: Double) {
        subtitleDelay = min(30, max(-30, value.isFinite ? value : 0))
        rememberChoices()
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

    /// Subtitle files beside the media that belong to it (`SubtitleNames`), the likeliest first.
    func externalSubtitleFiles() async -> [TrackChoice] {
        let media = file.entry.name, stream = streamed, lyrics = file.entry.kind == .audio
        var folder: URL?, siblings: [String] = []
        if let url = file.url, url.isFileURL { folder = url.deletingLastPathComponent() }
        else if let id = file.entry.vaultID, let item = try? await vault.item(id), let items = try? await vault.list(parent: item.parent) {
            siblings = items.filter { !$0.folder }.map(\.name)
        } else { return [] }
        let place = folder, listed = siblings
        // A folder can hold a hundred thousand files: listed and compared away from the main thread.
        let found = try? await BackgroundWork.run {
            let names = try place.map { try FileManager.default.contentsOfDirectory(atPath: $0.path) } ?? listed
            return SubtitleNames.matching(names, media: media, lyrics: lyrics, whole: stream)
        }
        return (found ?? []).map { TrackChoice(id: "external:" + $0, title: SubtitleNames.title($0, media: media)) }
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
