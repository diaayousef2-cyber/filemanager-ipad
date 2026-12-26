import Foundation
import FileManagerCore

/// Download choices kept between launches (UserDefaults; nothing private).
struct DownloadSettings: Codable, Equatable, Sendable {
    enum Subtitles: String, Codable, CaseIterable, Identifiable, Sendable {
        case preferred = "My languages", all = "All languages", none = "None"
        var id: Self { self }
        /// (The raw values are what is stored.)
        var title: String { switch self { case .preferred: "My Languages"; case .all: "All Languages"; case .none: "None" } }
    }
    enum SubtitlePlace: String, Codable, CaseIterable, Identifiable, Sendable {
        case inside = "In the video", beside = "As a file beside it"
        var id: Self { self }
        var title: String { switch self { case .inside: "In the Video"; case .beside: "In a File Beside It" } }
    }
    /// Downloads running at once.
    var activeDownloads = 3
    /// Connections per file (and parallel segments per stream).
    var connections = 8
    /// Bytes a second for all downloads together, while `limited`.
    var speedLimit: Int64 = 2_000_000
    var limited = false
    var schedule = DownloadSchedule()
    /// Tries a download again by itself when the network or the server gave up.
    var retries = true
    /// Finished files go into Videos, Music, Pictures, Documents, Compressed, Apps or General inside the download folder.
    var organizeByKind = false
    /// Save, Save As or Cancel before anything is downloaded.
    var askBefore = false
    /// Folders for sites and kinds of file; the first match counts. Public downloads only.
    var rules: [DownloadRule] = []
    /// Ask for the quality of every video. Off: one tap downloads the quality chosen last.
    var askQuality = false
    var quality = BrowserDownloadQuality.best
    var subtitles = Subtitles.preferred
    var subtitlePlace = SubtitlePlace.inside
    var artwork = true
    /// Public download folder, below the library ("Downloads" by default).
    var publicFolder = "Downloads"
    var cellular = true
    var notifyWhenDone = true
    /// The screen stays on while something downloads and the app is in front.
    var keepAwake = true
    /// Whether the saved file goes with its entry.
    var whenRemoving = DownloadRemoval.ask

    static let key = "downloadSettings"
    static let limits: [Int64] = [250_000, 500_000, 1_000_000, 2_000_000, 5_000_000, 10_000_000, 25_000_000]

    static func load() -> DownloadSettings {
        guard let data = UserDefaults.standard.data(forKey: key), let saved = try? JSONDecoder().decode(DownloadSettings.self, from: data) else { return DownloadSettings() }
        return saved.sanitized
    }
    func save() { if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: Self.key) } }

    /// The limit in force; zero is none.
    var rate: Int64 { limited ? speedLimit : 0 }

    var sanitized: DownloadSettings {
        var value = self
        value.activeDownloads = min(10, max(1, activeDownloads))
        value.connections = min(32, max(1, connections))
        value.speedLimit = min(1_000_000_000, max(10_000, speedLimit))
        value.schedule = schedule.sanitized
        value.rules = Array(rules.compactMap(\.sanitized).prefix(100))
        if (try? PathPolicy.existing(publicFolder)) == nil || publicFolder.isEmpty { value.publicFolder = "Downloads" }
        return value
    }

    init() {}
    private enum CodingKeys: String, CodingKey {
        case activeDownloads, connections, speedLimit, limited, schedule, retries, organizeByKind, askBefore, rules, quality, subtitles, subtitlePlace, artwork, publicFolder, cellular,
             notifyWhenDone, keepAwake, whenRemoving
        // The former switch was on for everyone; a tap now downloads the quality chosen last.
        case askQuality = "chooseQuality"
    }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = DownloadSettings()
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T { ((try? values.decodeIfPresent(T.self, forKey: key)) ?? nil) ?? fallback }
        activeDownloads = value(.activeDownloads, defaults.activeDownloads)
        connections = value(.connections, defaults.connections)
        speedLimit = value(.speedLimit, defaults.speedLimit)
        limited = value(.limited, defaults.limited)
        schedule = value(.schedule, defaults.schedule)
        retries = value(.retries, defaults.retries)
        organizeByKind = value(.organizeByKind, defaults.organizeByKind)
        askBefore = value(.askBefore, defaults.askBefore)
        rules = value(.rules, defaults.rules)
        askQuality = value(.askQuality, defaults.askQuality)
        quality = value(.quality, defaults.quality)
        subtitles = value(.subtitles, defaults.subtitles)
        subtitlePlace = value(.subtitlePlace, defaults.subtitlePlace)
        artwork = value(.artwork, defaults.artwork)
        publicFolder = value(.publicFolder, defaults.publicFolder)
        cellular = value(.cellular, defaults.cellular)
        notifyWhenDone = value(.notifyWhenDone, defaults.notifyWhenDone)
        keepAwake = value(.keepAwake, defaults.keepAwake)
        whenRemoving = value(.whenRemoving, defaults.whenRemoving)
    }

    /// The folder inside the download folder for a file of this kind.
    static func kindFolder(for name: String) -> String { DownloadCategory(name: name).folder }
}

/// Settings of the private library, sealed inside it.
struct VaultDownloadSettings: Codable, Sendable {
    /// The private download folder (nil: "Downloads" at the top level, made when needed).
    var folder: UUID?
}
