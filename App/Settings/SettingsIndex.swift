import SwiftUI

/// The pages of Settings.
enum SettingsPage: String, CaseIterable, Identifiable, Hashable, Sendable {
    case appearance, files, playback, downloads, storage, duplicates, security, backup, device
    var id: String { rawValue }
    var title: String {
        switch self {
        case .appearance: "Appearance"
        case .files: "Files & Folders"
        case .playback: "Playback"
        case .downloads: "Downloads"
        case .storage: "Storage"
        case .duplicates: "Find Duplicates"
        case .security: "Passcode & Security"
        case .backup: "Backup & Recovery"
        case .device: "Device Capabilities"
        }
    }
    var symbol: String {
        switch self {
        case .appearance: "paintbrush.fill"
        case .files: "folder.fill"
        case .playback: "play.fill"
        case .downloads: "arrow.down"
        case .storage: "internaldrive.fill"
        case .duplicates: "doc.on.doc.fill"
        case .security: "lock.shield.fill"
        case .backup: "externaldrive.fill.badge.checkmark"
        case .device: "stethoscope"
        }
    }
    var tint: Color {
        switch self {
        case .appearance: Design.accent
        case .files: Design.Topic.text.color
        case .playback: Design.Topic.music.color
        case .downloads: Design.Topic.downloads.color
        case .storage: Design.Topic.storage.color
        case .duplicates: Design.Topic.archives.color
        case .security: Design.Topic.videos.color
        case .backup: Design.Topic.documents.color
        case .device: Design.Topic.calm.color
        }
    }
    /// Exists only inside the private library: the public area never hints at one.
    var privateOnly: Bool { self == .security || self == .backup }
}

/// One thing a search in Settings can find: its row on a page.
struct SettingsEntry: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let page: SettingsPage
    var words = ""
    var privateOnly = false
    /// Switches that stand on the first page of Settings: a search shows the switch itself.
    static let monitor = "settings.monitor", touches = "settings.touches"
    /// The page that holds it; nil: the first one.
    var opens: SettingsPage? { id == Self.monitor || id == Self.touches ? nil : page }

    static let all: [SettingsEntry] = [
        .init(id: "appearance.mode", title: "Light or Dark", page: .appearance, words: "theme night automatic color mode"),
        .init(id: "appearance.accent", title: "Accent Color", page: .appearance, words: "tint theme"),
        .init(id: "appearance.background", title: "Background", page: .appearance, words: "pure black dark gray oled wallpaper page color"),
        .init(id: "files.folderColor", title: "Folder Color", page: .files, words: "folders tint tone calm"),
        .init(id: "files.size", title: "Thumbnail Size", page: .files, words: "icons tiles bigger smaller grid"),
        .init(id: "files.names", title: "Names on Photos and Videos", page: .files, words: "hide labels"),
        .init(id: "files.extensions", title: "File Extensions", page: .files, words: "show hide suffix"),
        .init(id: "files.hidden", title: "Show Hidden Files", page: .files, words: "dot invisible system"),
        .init(id: "files.largeVideos", title: "Large Video Tiles", page: .files, words: "wide"),
        .init(id: "files.group", title: "Group by Kind", page: .files, words: "sections folders photos videos"),
        .init(id: "files.kindOrder", title: "Kind Order", page: .files, words: "sections group folders photos videos first"),
        .init(id: "files.confirm", title: "Ask Before Deleting", page: .files, words: "confirm recently deleted trash"),
        .init(id: "playback.mute", title: "Mute All Media", page: .playback, words: "sound silent volume"),
        .init(id: "playback.resume", title: "Resume Where I Left Off", page: .playback, words: "position continue"),
        .init(id: "playback.repeat", title: "Repeat", page: .playback, words: "loop back and forth backward reverse shuffle play next"),
        .init(id: "playback.skip", title: "Double-Tap Skip", page: .playback, words: "seconds forward back jump"),
        .init(id: "playback.remaining", title: "Time Remaining", page: .playback, words: "clock duration"),
        .init(id: "playback.subtitles", title: "Subtitles", page: .playback, words: "captions size yellow background text"),
        .init(id: "playback.vlc", title: "VLC", page: .playback, words: "decoder player engine codec"),
        .init(id: "playback.speed", title: "Speed", page: .playback, words: "faster slower rate default"),
        .init(id: "playback.choices", title: "Remember Choices for Each File", page: .playback, words: "speed sound track subtitles"),
        .init(id: "playback.positions", title: "Playback Positions", page: .playback, words: "forget history clear resume"),
        .init(id: "playback.private", title: "Private Media", page: .playback, words: "lock screen picture in picture airplay", privateOnly: true),
        .init(id: "downloads", title: "Downloads", page: .downloads, words: "notifications notify finished retry screen on awake"),
        .init(id: "downloads.folder", title: "Download Folder", page: .downloads, words: "where save place"),
        .init(id: "downloads.ask", title: "Ask Before Downloading", page: .downloads, words: "save as name folder cancel question confirm"),
        .init(id: "downloads.organize", title: "Sort Downloads by Kind", page: .downloads, words: "folders videos music pictures"),
        .init(id: "downloads.rules", title: "Folders for Sites and Kinds", page: .downloads, words: "rules automatic sort extension"),
        .init(id: "downloads.removing", title: "When Removing a Download", page: .downloads, words: "delete keep file ask clear list"),
        .init(id: "downloads.active", title: "Downloads at Once", page: .downloads, words: "queue connections parallel threads"),
        .init(id: "downloads.limited", title: "Download Speed Limit", page: .downloads, words: "slow bandwidth rate"),
        .init(id: "downloads.cellular", title: "Cellular Data for Downloads", page: .downloads, words: "wi-fi hotspot mobile"),
        .init(id: "downloads.schedule", title: "Download Schedule", page: .downloads, words: "hours night time days plan"),
        .init(id: "downloads.background", title: "Keep Working in the Background", page: .downloads, words: "downloads transfers screen off away"),
        .init(id: "downloads.quality", title: "Video Quality for Downloads", page: .downloads, words: "streams subtitles 1080p 720p best"),
        .init(id: "downloads.updateDetection", title: "Update yt-dlp and gallery-dl", page: .downloads, words: "advanced detection extractor sites"),
        .init(id: "storage.kinds", title: "Storage by Kind", page: .storage, words: "space used free photos videos size"),
        .init(id: "storage.largest", title: "Largest Files", page: .storage, words: "big space size free up"),
        .init(id: "storage.trash", title: "Recently Deleted", page: .storage, words: "empty trash bin space"),
        .init(id: "storage.thumbnails", title: "Thumbnail Cache", page: .storage, words: "clear previews"),
        .init(id: "duplicates", title: "Find Duplicates", page: .duplicates, words: "copies same similar photos space"),
        .init(id: "security.change", title: "Change Passcode", page: .security, words: "digits code pin", privateOnly: true),
        .init(id: "security.biometrics", title: "Face ID", page: .security, words: "touch id biometrics", privateOnly: true),
        .init(id: "security.shuffle", title: "Shuffle Keypad", page: .security, words: "passcode digits order smudges", privateOnly: true),
        .init(id: "security.device", title: "Lock When the iPad Locks", page: .security, words: "device screen sleep power button", privateOnly: true),
        .init(id: "security.faceDown", title: "Lock When Placed Face Down", page: .security, words: "turn over table", privateOnly: true),
        .init(id: "security.lock", title: "Lock After Leaving", page: .security, words: "timeout grace", privateOnly: true),
        .init(id: "security.screenshots", title: "Hide from Screenshots", page: .security, words: "screen recording capture mirroring black", privateOnly: true),
        .init(id: "security.second", title: "Second Library", page: .security, words: "decoy passcode", privateOnly: true),
        .init(id: "security.integrity", title: "Check Library Integrity", page: .security, words: "damage damaged verify files check", privateOnly: true),
        .init(id: "security.findLost", title: "Find Lost Files", page: .security, words: "recover missing repair integrity check", privateOnly: true),
        .init(id: "backup.last", title: "Last Backup", page: .backup, words: "when date since new files", privateOnly: true),
        .init(id: "settings.backup", title: "Back Up Private Library", page: .backup, words: "copy usb drive save", privateOnly: true),
        .init(id: "settings.restore", title: "Restore from a Backup", page: .backup, words: "replace reset", privateOnly: true),
        .init(id: "backup.export", title: "Export Without Encryption", page: .backup, words: "decrypt copy", privateOnly: true),
        .init(id: monitor, title: "Hardware Monitor", page: .device, words: "processor cpu memory ram heat temperature"),
        .init(id: touches, title: "Show Touches", page: .device, words: "fingers dots screen recording film"),
        .init(id: "settings.diagnostics", title: "Device Capabilities", page: .device, words: "diagnostics livecontainer permissions camera microphone report")
    ]

    /// Every word of the query must start a word of the entry. Titles that match come before keywords.
    static func search(_ query: String, inLibrary: Bool, in entries: [SettingsEntry] = all) -> [SettingsEntry] {
        func fold(_ text: String) -> [String] {
            text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).split { !$0.isLetter && !$0.isNumber }.map(String.init)
        }
        let wanted = fold(query)
        guard !wanted.isEmpty else { return [] }
        func matches(_ words: [String]) -> Bool { wanted.allSatisfy { part in words.contains { $0.hasPrefix(part) } } }
        var titles: [SettingsEntry] = [], others: [SettingsEntry] = []
        for entry in entries where inLibrary || !(entry.privateOnly || entry.page.privateOnly) {
            let title = fold(entry.title)
            if matches(title) { titles.append(entry) } else if matches(title + fold(entry.page.title) + fold(entry.words)) { others.append(entry) }
        }
        return titles + others
    }
}
