import UIKit
import FileManagerCore

/// New folders and files, and names given in a question.
extension AppModel {
    /// Applies the prompt's text field. Invalid input leaves a toast instead of an error alert.
    func submitPrompt(_ prompt: ExplorerPrompt) {
        let text = promptText
        self.prompt = nil
        switch prompt {
        case .newFolder: newFolder(text)
        case .newText: newTextFile(text)
        case .rename(let item): rename(item, to: text)
        case .compress(let items): compress(items, name: text)
        case .folderWithSelection(let items): newFolder(text, containing: items)
        }
    }

    func newFolder(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = trimmed.isEmpty ? "New Folder" : trimmed, target = creationTarget, session = privateAlbumSession
        startJob("New folder", symbol: "folder.badge.plus", weight: .light) { job in
            let ledger = UndoLedger(self, "New Folder")
            switch target {
            case .vaultFolder(let parent):
                guard let session else { throw FMError.locked }
                let folder = try await self.vault.createFolder(name: value, parent: parent, uniquing: trimmed.isEmpty, session: session)
                ledger.add(.vaultAdded([.init(published: folder, session: session)])); self.reveal(folder.id.uuidString, of: job)
            case .publicFolder(let folder):
                let receipt = try await self.publicStore.createFolderPublication(value, in: folder, uniquing: trimmed.isEmpty)
                ledger.added(receipt); self.reveal(receipt.path, of: job)
            }
            ledger.record()
            job.outcome = "Created “" + value + "”"
        }
    }
    /// Creates a folder beside the items and moves them into it.
    func newFolder(_ name: String, containing items: [ExplorerEntry]) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = trimmed.isEmpty ? "New Folder" : trimmed
        let movable = items.filter { !$0.anchor && !$0.inTrash }
        guard let first = movable.first else { return }
        let session = privateAlbumSession, origin = fileInteractionSession, ids = identitiesForAction(movable)
        let target: FolderTarget = first.vaultID != nil ? .vaultFolder(first.parentID) : .publicFolder(PublicStore.parent(of: first.publicPath ?? ""))
        startJob("Grouping " + Format.count(movable.count, "item"), symbol: "folder.badge.plus", weight: .light) { job in
            let ledger = UndoLedger(self, "New Folder with Items")
            defer { ledger.record() }
            var moved = movable.count
            switch target {
            case .vaultFolder(let parent):
                guard let session else { throw FMError.locked }
                let top = try await self.vault.topLevel(movable.compactMap(\.vaultID))
                let byID = Dictionary(movable.compactMap { row in row.vaultID.map { ($0, row) } }, uniquingKeysWith: { a, _ in a })
                let folder = try await self.vault.createFolder(name: value, parent: parent, uniquing: true, session: session)
                ledger.add(.vaultAdded([.init(published: folder, session: session)]))
                let requests = try top.map { id -> VaultNamedMove in
                    guard let row = byID[id] else { throw FMError.conflict }; return try Self.namedMove(row, to: folder.id)
                }
                let made = try await self.vault.moveWithNames(requests, session: session)
                ledger.add(.vaultMoved(Swift.zip(requests, made).map { $0.0.reversed(after: $0.1) }))
                self.reveal(folder.id.uuidString, of: job)
            case .publicFolder(let folder):
                let created = try await self.publicStore.createFolderPublication(value, in: folder, uniquing: true)
                ledger.added(created)
                let paths = PublicStore.topLevel(movable.compactMap(\.publicPath))
                moved = try await self.movePublic(paths, to: created.path, identities: ids, ledger: ledger, job: job).count
                self.reveal(created.path, of: job)
            }
            guard self.fileInteractionSession == origin else { return }
            self.selecting = false
            self.announce(job, "Grouped " + Format.count(moved, "item") + " in “" + value + "”", symbol: "folder.fill", undo: ledger.record())
        }
    }
    /// Creates a text file and opens it in the editor.
    func newTextFile(_ name: String) {
        var value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { value = "Untitled.txt" }
        if ExplorerArrangement.pathExtension(value).isEmpty { value += ".txt" }
        let target = creationTarget, privateMode = inVault, token = epoch, session = privateAlbumSession
        startJob("New text file", symbol: "square.and.pencil", weight: .light) { job in
            let entry: ExplorerEntry, ledger = UndoLedger(self, "New Text File")
            switch target {
            case .vaultFolder(let parent):
                guard let session else { throw FMError.locked }
                let created = try await self.vault.createText(name: value, text: "", parent: parent, uniquing: true, session: session)
                entry = Self.entry(created); ledger.add(.vaultAdded([.init(published: created, session: session)]))
            case .publicFolder(let folder):
                let receipt = try await self.publicStore.savePublication(Data(), named: value, in: folder), path = receipt.path
                entry = ExplorerEntry(id: path, name: (path as NSString).lastPathComponent, kind: FileKind(extension: ExplorerArrangement.pathExtension(path)),
                                      size: 0, modified: Date(), publicPath: path, publicIdentity: receipt.identity)
                ledger.added(receipt)
            }
            ledger.record()
            guard !self.windowClosed, token == self.epoch, privateMode == self.inVault else { return }
            let file = try await self.open(entry)
            guard !self.windowClosed, token == self.epoch, privateMode == self.inVault else {
                if let reader = file.reader { await self.vault.release(reader) }; return
            }
            self.highlighted = entry.id
            self.presentPreview(file)
        }
    }

    // MARK: The clipboard

    /// Saves the clipboard's image, link or text as a new file.
    func pasteFromClipboard() {
        guard canImport, !obscured, !unlockPrompt, !settingsShown, opened == nil, stage.fullItem == nil else { return }
        guard let payload = readSystemPastePayload() else {
            showToast("Nothing to paste.", symbol: "doc.on.clipboard"); return
        }
        save(payload.data, named: payload.name, verb: "Saved")
    }
    /// Called only after an explicit Paste command or “Save Clipboard as File”.
    static func systemPastePayload() -> (data: Data, name: String)? {
        let board = UIPasteboard.general, stamp = Self.stamp()
        // The bytes as they were copied keep an animation, the sharpness and the size; only a picture without any is written anew.
        for (type, ext) in [("com.compuserve.gif", "gif"), ("public.heic", "heic"), ("public.jpeg", "jpg"), ("public.png", "png"), ("org.webmproject.webp", "webp")] {
            if let data = board.data(forPasteboardType: type), !data.isEmpty { return (data, "Pasted Image \(stamp).\(ext)") }
        }
        if let image = board.image, let data = image.pngData() { return (data, "Pasted Image \(stamp).png") }
        if let url = board.url, !url.isFileURL { return (Data((url.absoluteString + "\n").utf8), "Pasted Link \(stamp).txt") }
        if let text = board.string, !text.isEmpty { return (Data(text.utf8), "Pasted Text \(stamp).txt") }
        return nil
    }
    /// Publishes generated bytes into the open folder, or the usual one and the open album.
    func save(_ data: Data, named name: String, verb: String = "Created") {
        let target = creationTarget, session = privateAlbumSession, arrival = arrival(in: creationAlbum)
        startJob(verb == "Saved" ? "Saving clipboard" : "Creating “" + name + "”", symbol: "doc.badge.plus", weight: .light) { job in
            let ledger = UndoLedger(self, verb == "Saved" ? "Paste" : "New File"), made: String
            switch target {
            case .vaultFolder(let parent):
                guard let session else { throw FMError.locked }
                let created = try await self.vault.importData(data, name: name, parent: parent, uniquing: true, session: session)
                ledger.add(.vaultAdded([.init(published: created, session: session)])); made = created.id.uuidString
            case .publicFolder(let folder):
                let receipt = try await self.publicStore.savePublication(data, named: name, in: folder)
                ledger.added(receipt); made = receipt.path
            }
            self.reveal(made, of: job)
            let end = await self.settle(ledger, arrived: [made], arrival)
            self.announce(job, verb + " “" + name + "”", symbol: "doc.badge.plus", undo: end.undo)
        }
    }
    static func stamp(_ date: Date = Date()) -> String {
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return formatter.string(from: date)
    }
}
