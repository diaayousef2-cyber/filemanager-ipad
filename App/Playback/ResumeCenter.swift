import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import FileManagerCore

/// Where long videos and audio were left, so they start there next time.
///
/// Positions live in memory while playing. They reach disk only when playback pauses or
/// closes, the app goes to the background, and every three minutes at most during long playback:
/// public ones in a small JSON file (`Application Support/Playback Positions.json`), private ones
/// sealed inside the library (`resume.dat`). Locking writes the private book and forgets it.
@MainActor final class ResumeCenter: ObservableObject {
    static let shared = ResumeCenter()
    static let interval: TimeInterval = 180

    @Published private(set) var revision = 0
    private var publicURL: URL?
    private var publicBook: ResumeBook?
    private var publicReadFailed = false
    private var publicDirty = false
    private var publicChanges: Set<String> = []
    private var privateBook: ResumeBook?
    private var privateDirty = false
    private var privateChanges: Set<String> = []
    private var privateGeneration = UUID()
    private weak var vault: VaultStore?
    private var lastPublicWrite: ContinuousClock.Instant?
    private var lastPrivateWrite: ContinuousClock.Instant?
    private var writing: Task<Void, Never>?
    /// Private saves run one after another so an older book never overwrites a newer one.
    private var privateWriting: Task<Bool, Never>?
    private var publicWriteID: UInt64 = 0
    private var privateWriteID: UInt64 = 0

    func configure(publicURL: URL) {
        guard self.publicURL != publicURL else { return }
        if publicDirty { flush(publicRealm: true, privateRealm: false) }
        self.publicURL = publicURL; lastPublicWrite = nil; publicBook = nil; publicReadFailed = false; publicDirty = false; publicChanges.removeAll()
    }

    // MARK: Private library

    func openPrivate(vault: VaultStore, session: UUID? = nil) async {
        let generation = UUID(); privateGeneration = generation
        self.vault = vault
        let book = try? await vault.checkedResumeBook(session: session)
        guard privateGeneration == generation else { return }
        privateBook = book; lastPrivateWrite = nil; privateDirty = false; privateChanges.removeAll(); revision += 1
    }
    /// Called while locking: the book to seal before the library closes (nil when unchanged)
    /// and the save already under way (await it first, so the final book is written last).
    /// Nothing private stays in memory.
    func takePrivate() -> (book: ResumeBook?, pending: Task<Void, Never>?) {
        let book = privateBook, vault = vault, pending = privateWriting, dirty = privateDirty
        privateGeneration = UUID(); privateBook = nil; privateDirty = false; privateChanges.removeAll(); privateWriting = nil; revision += 1
        // A successful periodic write already sealed this generation. Never seal
        // it twice on lock, but give an in-flight failure one last try before lock.
        let barrier: Task<Void, Never>? = pending.map { write in
            Task {
                let saved = await write.value
                if !saved, !dirty, let book, let vault { try? await vault.saveResumeBook(book) }
            }
        }
        return (dirty ? book : nil, barrier)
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

    /// Remembers a position in memory; writes at most every three minutes while playing.
    func note(_ entry: ExplorerEntry, position: Double, duration: Double, periodic: Bool = false) {
        guard duration >= ResumeBook.minimumDuration, let key = Self.key(entry), entry.kind != .audio || duration >= Self.audioMinimum else { return }
        let now = Date()
        // Coalesce regular reports. Pause, stop and scrub capture the exact position.
        let advance = periodic ? 1.0 : 0
        if entry.vaultID != nil {
            guard privateBook != nil else { return }
            if privateBook!.record(key: key, name: entry.name, position: position, duration: duration, now: now, minimumAdvance: advance) { privateDirty = true; privateChanges.insert(key) }
        } else {
            if publicBook == nil { _ = loadedPublic() }
            guard !publicReadFailed else { return }
            if publicBook!.record(key: key, name: entry.name, position: position, duration: duration, now: now, minimumAdvance: advance) { publicDirty = true; publicChanges.insert(key) }
        }
        let isPrivate = entry.vaultID != nil
        if (isPrivate ? privateDirty : publicDirty), ready(privateRealm: isPrivate, after: Self.interval) {
            flush(publicRealm: !isPrivate, privateRealm: isPrivate)
        }
    }

    // MARK: Choices

    /// What was chosen for the file (speed, sound, tracks) the last time it was open.
    func choices(for entry: ExplorerEntry) -> MediaChoices? {
        guard let key = Self.key(entry) else { return nil }
        return entry.vaultID != nil ? privateBook?.choices[key] : loadedPublic().choices[key]
    }
    /// Written with the positions (a pause, closing, leaving the app), never on its own.
    func choose(_ value: MediaChoices, for entry: ExplorerEntry) {
        guard let key = Self.key(entry) else { return }
        if entry.vaultID != nil {
            guard privateBook?.choose(value, for: key, now: Date()) == true else { return }
            privateDirty = true; privateChanges.insert(key)
        } else {
            _ = loadedPublic()
            guard !publicReadFailed, publicBook?.choose(value, for: key, now: Date()) == true else { return }
            publicDirty = true; publicChanges.insert(key)
        }
    }

    // MARK: The end

    func finished(_ entry: ExplorerEntry) {
        guard let key = Self.key(entry) else { return }
        let isPrivate = entry.vaultID != nil
        if isPrivate {
            guard privateBook?.position(for: key) != nil || privateChanges.contains(key) else { return }
            privateBook?.forget(key); privateDirty = true; privateChanges.insert(key)
        } else {
            if publicBook == nil { _ = loadedPublic() }
            guard !publicReadFailed else { return }
            guard publicBook?.position(for: key) != nil || publicChanges.contains(key) else { return }
            publicBook?.forget(key); publicDirty = true; publicChanges.insert(key)
        }
        // A two-second loop has no saved position; its turns must never
        // force another pane's in-progress resume book to disk.
        flush(publicRealm: !isPrivate, privateRealm: isPrivate)
    }

    /// The open library's positions, most recent first.
    func recent(privateLibrary: Bool, limit: Int = 24) -> [(key: String, point: ResumePoint)] {
        privateLibrary ? (privateBook?.recent(limit: limit) ?? []) : loadedPublic().recent(limit: limit)
    }

    /// Duplicate cleanup needs membership, not a sorted history or media names.
    /// An unreadable book is not evidence that every playback position is disposable.
    func duplicateProtectedKeys(privateLibrary: Bool) throws -> Set<String> {
        let book: ResumeBook?
        if privateLibrary { book = privateBook }
        else {
            let loaded = loadedPublic()
            book = publicReadFailed ? nil : loaded
        }
        guard let book else { throw FMError.unsupported("Saved playback positions could not be checked. Review the duplicates individually.") }
        return Set(book.points.keys)
    }

    func forgetAll(privateLibrary: Bool) {
        if privateLibrary { guard let book = privateBook, book != ResumeBook() else { return }; privateBook = ResumeBook(); privateDirty = true }
        else { guard loadedPublic() != ResumeBook() else { return }; publicBook = ResumeBook(); publicDirty = true }
        flush(publicRealm: !privateLibrary, privateRealm: privateLibrary)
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
        publicBook = book; publicDirty = true; flush(publicRealm: true, privateRealm: false)
    }

    /// Closing/pausing a two-second preview cannot force another window's
    /// resume snapshot out. Lifecycle calls that cover the whole app still use flush().
    func flush(for entry: ExplorerEntry, ifOlderThan seconds: TimeInterval = 0) {
        guard let key = Self.key(entry) else { return }
        let isPrivate = entry.vaultID != nil
        guard (isPrivate ? privateChanges : publicChanges).contains(key), ready(privateRealm: isPrivate, after: seconds) else { return }
        flush(publicRealm: !isPrivate, privateRealm: isPrivate)
    }

    func flush() {
        flush(publicRealm: true, privateRealm: true)
    }

    /// A busy public pane must not postpone a private checkpoint (or vice
    /// versa). Wall-clock corrections cannot suppress or flood file writes.
    private func ready(privateRealm: Bool, after seconds: TimeInterval) -> Bool {
        guard seconds > 0, let last = privateRealm ? lastPrivateWrite : lastPublicWrite else { return true }
        return last.duration(to: .now) >= .seconds(seconds)
    }

    /// An explicit durability barrier (also useful to verify a failed-write retry).
    func waitForWrites() async {
        let publicWrite = writing, privateWrite = privateWriting
        await publicWrite?.value; _ = await privateWrite?.value
    }

    private func flush(publicRealm: Bool, privateRealm: Bool) {
        guard (publicRealm && publicDirty) || (privateRealm && privateDirty) else { return }
        var submitted = false
        if publicRealm, publicDirty, let url = publicURL, let book = publicBook {
            submitted = true; lastPublicWrite = .now; publicDirty = false
            publicWriteID &+= 1
            let id = publicWriteID, previous = writing, keys = publicChanges
            publicChanges.removeAll()
            writing = Task { [weak self] in
                await previous?.value
                let saved = await Task.detached(priority: .utility) {
                    do {
                        let data = try book.encoded()
                        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                        return true
                    } catch { return false }
                }.value
                guard let self, self.publicWriteID == id else { return }
                self.writing = nil
                if !saved, self.publicURL == url { self.publicDirty = true; self.publicChanges.formUnion(keys) }
            }
        }
        if privateRealm, privateDirty, let vault, let book = privateBook {
            submitted = true; lastPrivateWrite = .now; privateDirty = false
            privateWriteID &+= 1
            let id = privateWriteID, session = privateGeneration, previous = privateWriting, keys = privateChanges
            privateChanges.removeAll()
            privateWriting = Task { [weak self] in
                _ = await previous?.value
                let saved: Bool
                do { try await vault.saveResumeBook(book); saved = true }
                catch { saved = false }
                if let self, self.privateGeneration == session, self.privateWriteID == id {
                    self.privateWriting = nil
                    if !saved { self.privateDirty = true; self.privateChanges.formUnion(keys) }
                }
                return saved
            }
        }
        if submitted { revision += 1 }
    }

    private func loadedPublic() -> ResumeBook {
        if let publicBook { return publicBook }
        var book = ResumeBook()
        if let url = publicURL {
            do { book = try ResumeBook.decode(BoundedIO.read(url, limit: ResumeBook.maximumEncodedBytes)) }
            catch {
                // URLResourceValues can report an unknown file kind for a missing
                // component, losing ENOENT/ENOTDIR. lstat distinguishes that
                // provable absence from unreadable existing data, including a link.
                publicReadFailed = !url.withUnsafeFileSystemRepresentation { path in
                    guard let path else { return false }
                    var info = stat()
                    return lstat(path, &info) != 0 && (errno == ENOENT || errno == ENOTDIR)
                }
            }
        }
        publicBook = book
        return book
    }
}
