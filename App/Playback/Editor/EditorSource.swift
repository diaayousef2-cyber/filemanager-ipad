import AVFoundation
import FileManagerCore

/// A file opened for an editor or an export, apart from any player: closing the player, or the editor
/// itself, does not take it away from an export under way.
struct EditorSource {
    /// The library as it was when the file was asked for.
    let session: UUID
    let asset: AVURLAsset
    var lease: ClipSourceLease? = nil

    /// Nil when the library changed meanwhile, or `wanted` no longer holds.
    @MainActor static func open(_ entry: ExplorerEntry, in model: AppModel, wanted: () -> Bool = { true }) async throws -> EditorSource? {
        guard wanted(), !Task.isCancelled else { return nil }
        let session = model.presentationID
        let file = try await model.open(entry)
        guard session == model.presentationID, wanted(), !Task.isCancelled else {
            if let reader = file.reader { reader.revoke(); await model.vault.release(reader) }
            return nil
        }
        if let reader = file.reader {
            guard let loader = EncryptedAssetLoader(reader: reader, name: entry.name, sourceID: file.id) else {
                reader.revoke(); await model.vault.release(reader); throw FMError.invalidData
            }
            return EditorSource(session: session, asset: loader.asset, lease: ClipSourceLease(loader: loader, vault: model.vault))
        }
        return file.url.map { EditorSource(session: session, asset: AVURLAsset(url: $0)) }
    }
}
