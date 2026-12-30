import Foundation
import FileManagerCore

/// A text file being read and edited. What was typed is also kept in `AppModel.previewWorkspace`, which survives a
/// lock, the browser button and the document's screen itself.
@MainActor @Observable final class TextDraft {
    nonisolated static let limit = 8 * 1_048_576
    let file: OpenFile
    var text = "" { didSet { if loaded, !Self.same(text, oldValue) { edits += 1; keep() } } }
    /// Counts the changes, so that nobody has to compare whole texts.
    private(set) var edits = 0
    private(set) var original = ""
    private(set) var loaded = false
    private(set) var saving = false
    /// The file is not UTF-8, which it is saved as.
    private(set) var encoding: String?
    /// Why it cannot be shown.
    private(set) var failure: String?
    /// Why it was not saved.
    var problem: String?
    /// The file was changed in another window or app since it was read: the owner decides what happens to this text.
    var clash = false
    /// The bytes and the file the text was read from: only these may be replaced.
    @ObservationIgnored private var baseline: Data?
    @ObservationIgnored private var identity: PublicFileIdentity?
    @ObservationIgnored private var session: UUID?
    init(_ file: OpenFile) { self.file = file }
    /// The long texts that wait to be taken over. Whoever puts `previewWorkspace` away calls `settleAll` first.
    private static let waiting = NSHashTable<TextDraft>.weakObjects()
    static func settleAll() { for draft in waiting.allObjects { draft.settle() } }

    /// Something was typed that is not in the file. Worked out once for each change: the texts may be long.
    private(set) var unsaved = false
    var savable: Bool { unsaved && !saving && !locked && baseline != nil }
    /// Only to read: deleted, or shown as text against its name in an encoding that was guessed. Saved as UTF-8, a file that is
    /// no text would be destroyed.
    var locked: Bool { file.entry.inTrash || file.forced && (encoding != nil || !loaded) }

    /// Typed and still only in the text view. A long text is taken over when typing pauses: reading all of it with every
    /// key would hold the keys up.
    @ObservationIgnored private var typed: (() -> String)?
    @ObservationIgnored private var typedSince: ContinuousClock.Instant?
    @ObservationIgnored private var settling: Task<Void, Never>?
    /// The text view changed. `read` gives its whole text.
    func touch(atOnce: Bool, _ read: @escaping () -> String) {
        guard loaded else { return }
        typed = read
        if atOnce { settle(); return }
        if !unsaved { unsaved = true }
        Self.waiting.add(self)
        let now = ContinuousClock.now, since = typedSince ?? now
        typedSince = since
        settling?.cancel()
        if now - since > .seconds(3) { settle(); return }
        settling = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            self?.settle()
        }
    }
    /// To the byte: Swift takes Arabic marks in another order, or an accent written otherwise, for the same text.
    private static func same(_ a: String, _ b: String) -> Bool {
        let equal = a.utf8.withContiguousStorageIfAvailable { a in b.utf8.withContiguousStorageIfAvailable { b in a.count == b.count && (a.count == 0 || memcmp(a.baseAddress!, b.baseAddress!, a.count) == 0) } }
        return equal.flatMap { $0 } ?? a.utf8.elementsEqual(b.utf8)
    }
    /// Takes over what was typed, before anything is done with the text.
    func settle() {
        guard let read = typed else { return }
        settling?.cancel(); settling = nil; typed = nil; typedSince = nil
        Self.waiting.remove(self)
        var now = read()
        now.makeContiguousUTF8()
        if Self.same(now, text) { keep() } else { text = now }
    }

    @ObservationIgnored private weak var model: AppModel?
    private func keep() {
        let changed = typed != nil || !Self.same(text, original)
        if unsaved != changed { unsaved = changed }
        guard let model, model.opened?.id == file.id else { return }
        model.previewWorkspace.note = changed ? text : nil
        model.previewWorkspace.noteBaseline = changed ? baseline : nil
        model.previewWorkspace.noteIdentity = changed ? identity : nil
    }

    func load(_ model: AppModel) async {
        guard !loaded else { return }
        self.model = model
        let session = model.privateAlbumSession, origin = model.fileInteractionSession, file = file
        failure = nil
        do {
            if file.reader != nil, session == nil { throw FMError.locked }
            if let refusal = file.refusal { throw FMError.unsupported(refusal) }
            let (decoded, digest, found) = try await BackgroundWork.run { () throws -> (TextDecoding.Result, Data, PublicFileIdentity?) in
                let found = file.url.flatMap(PublicFileIdentity.read)
                if let expected = file.entry.publicIdentity, found != expected { throw FMError.unsupported("The file moved or was replaced. Open it again from its folder.") }
                if file.entry.size > Int64(Self.limit) { throw FMError.unsupported("Text files over " + Format.bytes(Self.limit) + " cannot be edited here. Share it to open it in another app.") }
                let data = try file.data(limit: Self.limit)
                guard file.url.flatMap(PublicFileIdentity.read) == found else { throw FMError.conflict }
                guard let decoded = Self.decode(data) else { throw FMError.unsupported("This is not text in an encoding the app knows. Share it to open it in another app.") }
                return (decoded, Checksum.sha256(data), found)
            }
            guard !Task.isCancelled, origin == model.fileInteractionSession, model.opened?.id == file.id, file.reader == nil || session == model.privateAlbumSession else { return }
            let kept = model.previewWorkspace
            self.session = session
            baseline = kept.note == nil ? digest : kept.noteBaseline ?? digest
            identity = kept.note == nil ? found : kept.noteIdentity ?? found
            encoding = decoded.encoding
            original = decoded.text; original.makeContiguousUTF8(); text = kept.note ?? original; unsaved = !Self.same(text, original); loaded = true
        } catch is CancellationError {} catch { failure = FileJob.message(error) }
    }
    /// What the core is certain of, then the system's guess among the older encodings.
    nonisolated static func decode(_ data: Data) -> TextDecoding.Result? {
        if let known = TextDecoding.decode(data) { return known }
        guard !data.prefix(4_096).contains(0) else { return nil }
        var text: NSString?, lossy: ObjCBool = false
        let found = NSString.stringEncoding(for: data, encodingOptions: [.allowLossyKey: false], convertedString: &text, usedLossyConversion: &lossy)
        guard found != 0, !lossy.boolValue, let text else { return nil }
        return .init(text: text as String, encoding: String.localizedName(of: String.Encoding(rawValue: found)))
    }

    /// Keeps this text as a file of its own beside the one that was changed meanwhile.
    func saveCopy(_ model: AppModel) {
        settle()
        guard unsaved, !saving, model.opened?.id == file.id else { return }
        let content = text, session = session, origin = model.fileInteractionSession, entry = file.entry
        let stem = (entry.name as NSString).deletingPathExtension, ext = (entry.name as NSString).pathExtension
        let name = stem + " (my version)" + (ext.isEmpty ? "" : "." + ext)
        saving = true
        model.startJob("Saving " + name, symbol: "square.and.arrow.down", weight: .light, onError: { [self] in problem = FileJob.message($0) }, cleanup: { [self] in saving = false }) { [self] job in
            try await model.saveGeneratedData(Data(content.utf8), name: name, source: entry, session: session)
            guard origin == model.fileInteractionSession, model.opened?.id == file.id else { return }
            original = content; keep()
            model.announce(job, "Saved as “" + name + "”", symbol: "doc.badge.plus", undo: nil)
        }
    }

    func save(_ model: AppModel) {
        settle()
        guard savable, let expected = baseline else { return }
        let content = text, identity = identity, origin = model.fileInteractionSession, session = session, file = file
        guard model.opened?.id == file.id, file.reader == nil || (session != nil && session == model.privateAlbumSession) else { return }
        saving = true
        model.startJob("Saving " + file.entry.name, symbol: "square.and.arrow.down", weight: .light, onError: { [self] error in
            if (error as? FMError) == .conflict { clash = true } else { problem = FileJob.message(error) }
        }, cleanup: { [self] in saving = false }) { [self] _ in
            let digest = try await BackgroundWork.run { Checksum.sha256(Data(content.utf8)) }
            guard origin == model.fileInteractionSession else { throw CancellationError() }
            var rebound: (PublicFileIdentity, PublicFileIdentity)?, saved = identity
            if let id = file.entry.vaultID {
                guard let session else { throw FMError.locked }
                try await model.vault.saveText(id, text: content, expectedDigest: expected, session: session)
            } else if let path = file.entry.publicPath {
                let (old, new) = try await model.publicStore.writeText(content, path: path, expectedDigest: expected, expectedIdentity: identity)
                saved = new
                if let old, let new, old != new { rebound = (old, new) }
            }
            if origin == model.fileInteractionSession, model.opened?.id == file.id {
                original = content; baseline = digest; self.identity = saved; encoding = nil
                if let saved { model.opened?.entry.publicIdentity = saved }
                keep()
            }
            // The text is saved already; what follows must not say that it is not.
            if let path = file.entry.publicPath, let (old, new) = rebound {
                do { try await model.rebindPublicAlbumOriginal(path: path, from: old, to: new) }
                catch { if origin == model.fileInteractionSession { model.notice = "The document is saved, but an album no longer finds it. Choose Find Moved Originals in that album." } }
            }
        }
    }
}
