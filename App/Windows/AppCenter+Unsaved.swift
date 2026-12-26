import UIKit
import FileManagerCore

/// Text that was typed and not saved survives also when iPadOS ends the app while it is away (`UnsavedTexts`).
/// In front it is in memory only, as before; the file goes when the app is back.
extension AppCenter {
    private var unsavedURL: URL { support.appendingPathComponent("Unsaved Text.json") }

    /// The app has been left. Before a lock is asked for: the library must still be able to seal its texts.
    func keepUnsavedTexts() {
        let texts = openWindows.flatMap { $0.unsavedFiles() }.compactMap { entry, draft -> UnsavedTexts.Text? in
            guard entry.vaultID == nil, let path = entry.publicPath, let note = draft.note else { return nil }
            return .init(path: path, text: note)
        }
        write(texts, typed: Self.sealable(openWindows))
    }
    /// The app is back. What a locked library has sealed stays until that library opens.
    func forgetUnsavedTexts() { write([], typed: nil) }

    /// The private texts of `windows`, as the library seals them; nil without any.
    static func sealable(_ windows: [AppModel]) -> Data? {
        let drafts = windows.filter(\.inVault).flatMap { $0.unsavedTexts() }
        return drafts.isEmpty ? nil : try? JSONEncoder().encode(VaultWorkspace(folders: [], destination: .files, query: "", drafts: drafts, textsOnly: true))
    }
    private func write(_ texts: [UnsavedTexts.Text], typed: Data?) {
        // Before the first reading, what is there belongs to the run before.
        guard unsavedRead else { return }
        let url = unsavedURL, previous = unsavedSave, rescues = rescues, vault = vault
        guard !texts.isEmpty || typed != nil || !sealedTexts.isEmpty || !pendingPublicTexts.isEmpty || !lastSavedTexts.isEmpty || previous != nil else { return }
        let ticket = UUID()
        unsavedSaveID = ticket
        unsavedSave = Task {
            defer { if unsavedSaveID == ticket { unsavedSave = nil; unsavedSaveID = nil } }
            // Seal before a pending lock closes this session. A seal failure must not
            // prevent independent public drafts in the same background snapshot being saved.
            let privateText: Data?, failedSeal: Bool
            do { if let typed { privateText = try await vault.sealWorkspace(typed) } else { privateText = nil }; failedSeal = false }
            catch { privateText = nil; failedSeal = true }
            await previous?.value
            await rescues?.value
            var value = UnsavedTexts(texts: pendingPublicTexts, sealed: sealedTexts)
            for text in texts where !value.texts.contains(text) { value.texts.append(text) }
            if let privateText { value.sealed.append(privateText) }
            if failedSeal {
                // Preserve the prior opaque private recovery records, not plaintext.
                // Wait for the earlier writer above so its just-published records are included.
                for old in lastSavedTexts.sealed where !value.sealed.contains(old) { value.sealed.append(old) }
                shown?.showToast("Some unsaved changes could not be backed up. Keep the app open.", symbol: "exclamationmark.triangle")
            }
            guard value != lastSavedTexts else { return }
            let snapshot = value
            do {
                try await BackgroundWork.run { try snapshot.write(url) }
                lastSavedTexts = snapshot
            } catch {
                shown?.showToast("Unsaved changes could not be backed up. Keep the app open.", symbol: "exclamationmark.triangle")
            }
        }
    }

    /// At the start, once: public texts become files; private ones wait for their library.
    func readUnsavedTexts() async {
        guard !unsavedRead, !readingUnsaved, let window = openWindows.first else { return }
        readingUnsaved = true
        defer { readingUnsaved = false }
        let url = unsavedURL, kept: UnsavedTexts?
        do { kept = try await BackgroundWork.run { try UnsavedTexts.load(url) } }
        catch {
            // In particular after reboot with protected data still unavailable. Leave it alone;
            // a later foreground transition retries. A broken record is never cleaned as empty.
            window.showToast("Unsaved text could not be read. Its recovery copy has been kept.", symbol: "exclamationmark.triangle")
            return
        }
        unsavedRead = true
        guard let kept else { return }
        lastSavedTexts = kept
        sealedTexts += kept.sealed; sealedWorkspaces += kept.sealed
        for text in kept.texts {
            var draft = PreviewWorkspace(); draft.note = text.text
            let name = AppModel.name(of: text.path)
            rescue(draft, of: ExplorerEntry(id: text.path, name: name, kind: FileKind(extension: (name as NSString).pathExtension), size: 0, modified: .distantPast, publicPath: text.path), from: window)
        }
        forgetUnsavedTexts()
    }
    /// iPadOS may stop the app a moment after it was left: what is being written then is finished first.
    func holdForWrites() {
        var hold = UIBackgroundTaskIdentifier.invalid
        func end() {
            guard hold != .invalid else { return }
            UIApplication.shared.endBackgroundTask(hold); hold = .invalid
        }
        hold = UIApplication.shared.beginBackgroundTask(withName: "Saving") { MainActor.assumeIsolated { end() } }
        let browser = privateBrowser
        Task {
            await pendingLock?.value
            await unsavedSave?.value
            await ResumeCenter.shared.waitForWrites()
            await browser?.vaultWrites?.value
            end()
        }
    }
}
