import Foundation
import FileManagerCore

/// Where long videos and audio were left, so they start there next time.
///
/// Positions live in memory while playing. They reach disk only when playback pauses or
/// closes, the app goes to the background, and at most once a minute during long playback:
/// public ones in a small JSON file (`Application Support/Playback Positions.json`), private ones
/// sealed inside the library (`resume.dat`). Locking writes the private book and forgets it.
@MainActor final class ResumeCenter: ObservableObject {
    static let shared = ResumeCenter()
    static let interval: TimeInterval = 60

    @Published private(set) var revision = 0
    private var publicURL: URL?
    private var publicBook: ResumeBook?
    private var publicDirty = false
    private var privateBook: ResumeBook?
    private var privateDirty = false
    private var privateTouched = false
    private var privateGeneration = UUID()
    private weak var vault: VaultStore?
    private var lastWrite = Date.distantPast
    private var writing: Task<Void, Never>?
    /// Private saves run one after another so an older book never overwrites a newer one.
    private var privateWriting: Task<Void, Never>?

    func configure(publicURL: URL) {
        guard self.publicURL != publicURL else { return }
        if publicDirty { flush() }
        self.publicURL = publicURL; publicBook = nil; publicDirty = false
    }

    // MARK: Private library

    func openPrivate(vault: VaultStore) async {
        let generation = UUID(); privateGeneration = generation
        self.vault = vault
        let book = await vault.resumeBook()
        guard privateGeneration == generation else { return }
        privateBook = book; privateDirty = false; privateTouched = false; revision += 1
    }
    /// Called while locking: the book to seal before the library closes (nil when unchanged)
    /// and the save already under way (await it first, so the final book is written last).
    /// Nothing private stays in memory.
    func takePrivate() -> (book: ResumeBook?, pending: Task<Void, Never>?) {
        defer { privateGeneration = UUID(); privateBook = nil; privateDirty = false; privateTouched = false; privateWriting = nil; revision += 1 }
        return (privateTouched ? privateBook : nil, privateWriting)
    }

    // MARK: Positions

    private static func key(_ entry: ExplorerEntry) -> String? {
        guard entry.trashedID == nil, entry.kind == .video || entry.kind == .audio else { return nil }
        return entry.vaultID?.uuidString ?? entry.publicPath
    }

    /// Settings → Media → Resume Where I Left Off. Off, media start from the beginning.
    static let autoResumeKey = "autoResumeMedia"

    /// Where the media should start: the remembered position when resuming is on.
    func startPosition(for entry: ExplorerEntry) -> Double? {
        guard UserDefaults.standard.object(forKey: Self.autoResumeKey) as? Bool ?? true else { return nil }
        return position(for: entry)
    }

    func position(for entry: ExplorerEntry) -> Double? {
        guard let key = Self.key(entry) else { return nil }
        if entry.vaultID != nil { return privateBook?.position(for: key) }
        return loadedPublic().position(for: key)
    }

    /// Songs shorter than this start from the beginning (albums play in order); videos,
    /// podcasts and audiobooks continue.
    static let audioMinimum = 600.0

    /// Remembers a position in memory; writes at most once a minute while playing.
    func note(_ entry: ExplorerEntry, position: Double, duration: Double, periodic: Bool = false) {
        guard duration >= ResumeBook.minimumDuration, let key = Self.key(entry), entry.kind != .audio || duration >= Self.audioMinimum else { return }
        let now = Date()
        // Coalesce regular reports. Pause, stop and scrub capture the exact position.
        let advance = periodic ? 1.0 : 0
        if entry.vaultID != nil {
            guard privateBook != nil else { return }
            if privateBook!.record(key: key, name: entry.name, position: position, duration: duration, now: now, minimumAdvance: advance) { privateDirty = true; privateTouched = true }
        } else {
            if publicBook == nil { _ = loadedPublic() }
            if publicBook!.record(key: key, name: entry.name, position: position, duration: duration, now: now, minimumAdvance: advance) { publicDirty = true }
        }
        if (publicDirty || privateDirty) && now.timeIntervalSince(lastWrite) >= Self.interval { flush() }
    }

    func finished(_ entry: ExplorerEntry) {
        guard let key = Self.key(entry) else { return }
        if entry.vaultID != nil { if privateBook?.position(for: key) != nil { privateBook?.forget(key); privateDirty = true; privateTouched = true } }
        else { var book = loadedPublic(); if book.position(for: key) != nil { book.forget(key); publicBook = book; publicDirty = true } }
        flush()
    }

    /// The open library's positions, most recent first.
    func recent(privateLibrary: Bool, limit: Int = 24) -> [(key: String, point: ResumePoint)] {
        privateLibrary ? (privateBook?.recent(limit: limit) ?? []) : loadedPublic().recent(limit: limit)
    }

    func forgetAll(privateLibrary: Bool) {
        if privateLibrary { guard privateBook != nil else { return }; privateBook = ResumeBook(); privateDirty = true; privateTouched = true }
        else { publicBook = ResumeBook(); publicDirty = true }
        flush()
    }

    /// Public renames, moves and deletions carry positions along.
    func relocate(from source: String, to destination: String?) {
        relocate(using: PublicPathMap([(source, destination)]))
    }
    func relocate(using map: PublicPathMap) {
        var book = loadedPublic()
        let before = book
        book.relocate(using: map.resolve)
        guard book != before else { return }
        publicBook = book; publicDirty = true; flush()
    }

    /// Writes unless the positions were written less than `seconds` ago (quick pauses and plays).
    func flush(ifOlderThan seconds: TimeInterval) {
        if Date().timeIntervalSince(lastWrite) >= seconds { flush() }
    }

    func flush() {
        guard publicDirty || privateDirty else { return }
        lastWrite = Date()
        if publicDirty, let url = publicURL, let book = publicBook {
            publicDirty = false
            let previous = writing
            writing = Task.detached(priority: .utility) {
                await previous?.value
                guard let data = try? JSONEncoder().encode(book) else { return }
                try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            }
        }
        if privateDirty, let vault, let book = privateBook {
            privateDirty = false
            let previous = privateWriting
            privateWriting = Task { await previous?.value; try? await vault.saveResumeBook(book) }
        }
        revision += 1
    }

    private func loadedPublic() -> ResumeBook {
        if let publicBook { return publicBook }
        var book = ResumeBook()
        if let url = publicURL, let data = try? BoundedIO.read(url, limit: 4 * 1_048_576), let decoded = try? ResumeBook.decode(data) { book = decoded }
        publicBook = book
        return book
    }
}
