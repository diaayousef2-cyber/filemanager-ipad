import Foundation

/// The hours in which queued downloads may run, for example 1:00 to 7:00 on weekdays.
public struct DownloadSchedule: Codable, Equatable, Sendable {
    public var enabled = false
    /// Minutes after midnight. A stop before (or at) the start is on the next day; equal means all day.
    public var start = 60
    public var stop = 7 * 60
    /// Days the window starts on, 1 (Sunday) to 7 as in `Calendar`.
    public var days: Set<Int> = [1, 2, 3, 4, 5, 6, 7]

    public init(enabled: Bool = false, start: Int = 60, stop: Int = 420, days: Set<Int> = [1, 2, 3, 4, 5, 6, 7]) {
        self.enabled = enabled; self.start = start; self.stop = stop; self.days = days
    }
    public var sanitized: DownloadSchedule {
        var value = self
        value.start = min(1439, max(0, start)); value.stop = min(1439, max(0, stop)); value.days = days.intersection(1...7)
        if value.days.isEmpty { value.days = Set(1...7) }
        return value
    }

    /// The window that holds `date`, or the next one.
    public func window(at date: Date, calendar: Calendar = .current) -> DateInterval? {
        let rules = sanitized
        let today = calendar.startOfDay(for: date)
        // Yesterday's window can reach into today.
        for offset in -1...8 {
            guard let day = calendar.date(byAdding: .day, value: offset, to: today), rules.days.contains(calendar.component(.weekday, from: day)),
                  let from = Self.time(rules.start, on: day, calendar),
                  let endDay = rules.stop > rules.start ? day : calendar.date(byAdding: .day, value: 1, to: day),
                  let to = Self.time(rules.stop, on: endDay, calendar), to > from else { continue }
            if date < to { return DateInterval(start: from, end: to) }
        }
        return nil
    }
    private static func time(_ minutes: Int, on day: Date, _ calendar: Calendar) -> Date? {
        calendar.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: day)
    }

    public func allows(_ date: Date, calendar: Calendar = .current) -> Bool {
        guard enabled else { return true }
        return window(at: date, calendar: calendar).map { $0.start <= date } ?? true
    }
    /// When the answer of `allows` changes next.
    public func change(after date: Date, calendar: Calendar = .current) -> Date? {
        guard enabled, let window = window(at: date, calendar: calendar) else { return nil }
        return window.start <= date ? window.end : window.start
    }
}

/// Waits between automatic attempts of a download whose server or network gave up: soon at first, then
/// less often, for about a day.
public enum RetryPlan {
    public static func delay(attempt: Int, jitter: Double = Double.random(in: 0.85...1.15)) -> TimeInterval? {
        let steps: [TimeInterval] = [15, 60, 180, 600, 1_200, 1_800]
        guard attempt >= 1, attempt <= 48 else { return nil }
        return steps[min(attempt, steps.count) - 1] * min(1.5, max(0.5, jitter))
    }
}

/// What a file is, for the downloads list and for sorting into folders.
public enum DownloadCategory: String, Codable, CaseIterable, Identifiable, Sendable {
    case video, audio, image, document, archive, app, other
    public var id: Self { self }

    private static let apps: Set<String> = ["ipa", "apk", "apks", "xapk", "dmg", "exe", "msi", "pkg", "deb", "rpm", "appx", "msix", "appimage"]
    private static let documents: Set<String> = ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key", "epub", "mobi", "azw3", "rtf", "txt", "md", "csv", "odt", "ods", "odp"]

    public init(name: String) {
        let ext = Self.ext(name)
        if Self.apps.contains(ext) { self = .app; return }
        switch FileKind(extension: ext) {
        case .video: self = .video
        case .audio: self = .audio
        case .image: self = .image
        case .archive: self = .archive
        case .folder: self = .other
        case .pdf, .text, .html, .document: self = ext.isEmpty || (FileKind(extension: ext) == .document && !Self.documents.contains(ext)) ? .other : .document
        }
    }
    static func ext(_ name: String) -> String {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return "" }
        return name[name.index(after: dot)...].lowercased()
    }
    public var title: String {
        switch self {
        case .video: "Videos"; case .audio: "Music"; case .image: "Pictures"; case .document: "Documents"
        case .archive: "Archives"; case .app: "Apps"; case .other: "Other"
        }
    }
    /// The folder a file is sorted into. The names are those of earlier versions.
    public var folder: String {
        switch self {
        case .archive: "Compressed"
        case .other: "General"
        default: title
        }
    }
    public var symbol: String {
        switch self {
        case .video: "film"; case .audio: "music.note"; case .image: "photo"; case .document: "doc.text"
        case .archive: "archivebox"; case .app: "square.stack.3d.up"; case .other: "doc"
        }
    }
}

/// "Files from this site, or of these kinds, go into that folder."
public struct DownloadRule: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    /// "example.com" (its subdomains too), or empty for every site.
    public var site: String
    /// Empty: every kind of file.
    public var extensions: [String]
    /// Below the library ("Movies/Lessons").
    public var folder: String

    public init(id: UUID = UUID(), site: String = "", extensions: [String] = [], folder: String = "Downloads") {
        self.id = id; self.site = site; self.extensions = extensions; self.folder = folder
    }
    /// What a person typed, tidied: "https://www.Example.com/a" is example.com, ".MP4, mkv" is mp4 and mkv.
    public var sanitized: DownloadRule? {
        var rule = self
        var host = site.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let url = URL(string: host), let named = url.host { host = named } else { host = String(host.split(separator: "/").first ?? "") }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        if host.hasPrefix("*.") { host.removeFirst(2) }
        rule.site = host
        var seen = Set<String>()
        rule.extensions = extensions.flatMap { $0.split(whereSeparator: { ", ;.\n".contains($0) }) }.map { $0.lowercased() }.filter { !$0.isEmpty && seen.insert($0).inserted }
        guard (try? PathPolicy.validate(folder)) != nil, !folder.isEmpty, !rule.site.isEmpty || !rule.extensions.isEmpty else { return nil }
        return rule
    }
    public func matches(host: String?, name: String) -> Bool {
        if !site.isEmpty {
            guard let host = host?.lowercased(), host == site || host.hasSuffix("." + site) else { return false }
        }
        return extensions.isEmpty || extensions.contains(DownloadCategory.ext(name))
    }
    /// The first rule for a file; the most particular ones should come first in the list.
    public static func folder(_ rules: [DownloadRule], hosts: [String?], name: String) -> String? {
        rules.first { rule in hosts.contains { rule.matches(host: $0, name: name) } }?.folder
    }
}
