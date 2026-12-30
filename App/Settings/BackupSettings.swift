import SwiftUI
import UniformTypeIdentifiers
import FileManagerCore

/// Backing up, restoring and exporting the private library.
struct BackupSettings: View {
    @EnvironmentObject private var model: AppModel
    let session: UUID
    private var current: Bool { model.inVault && model.privateAlbumSession == session }
    private enum FolderPurpose { case backup, restore, export }
    private struct RestoreSource: Identifiable {
        let id = UUID()
        let url: URL
        let progress = Progress(totalUnitCount: -1)
    }
    @State private var folderPurpose = FolderPurpose.backup
    @State private var choosingFolder = false
    @State private var question: Confirmation?
    @State private var message: String?
    @State private var mainLibrary = false
    @State private var restoreSource: RestoreSource?
    @State private var guide = false
    @State private var looking = false
    /// A checked backup in which small lists are damaged: the owner decides.
    @State private var incomplete: VaultStore.Replacement?
    /// What came into the library since the last backup.
    @State private var since: FolderStatistics?

    var body: some View {
        SettingsForm("Backup & Recovery") {
            Section {
                last.setting("backup.last")
                Button { choose(.backup) } label: { RowLabel("Back Up Private Library…", detail: "Save a copy outside the app, or choose an existing backup to update it.", symbol: "externaldrive.badge.plus") }
                    .shimmer(looking, radius: Design.Radius.control).disabled(looking)
                    .accessibilityIdentifier("settings.backup").setting("settings.backup")
                Button { guide = true } label: { RowLabel("How Backups Work", symbol: "questionmark", tint: Design.Topic.calm.color) }
            } header: { Text("Encrypted Backup") } footer: {
                Text("Keep your passcode. You’ll need it to restore on an iPad or open the backup in the Windows recovery tool.")
                    .foregroundStyle(Design.detailInk)
            }
            if mainLibrary {
                Section("Restore") {
                    Button {
                        question = Confirmation("Reset both private libraries?",
                                                message: "Restoring replaces everything in both private libraries, including files, Recently Deleted, passcodes and unfinished transfers. This cannot be undone. Public files and app preferences stay. Keep a separate backup first. Enough free space for the restored copy is required.",
                                                action: "Choose Backup…") { choose(.restore) }
                    } label: { RowLabel("Restore from a Backup…", detail: "Replaces both private libraries. Your public files stay as they are.", symbol: "arrow.counterclockwise", destructive: true) }
                        .accessibilityIdentifier("settings.restore").setting("settings.restore")
                }
            }
            Section("Unencrypted Export") {
                Button {
                    question = Confirmation("Create an unencrypted copy of the entire library?",
                                            message: "Every file and folder is copied to a new folder you choose, readable without a passcode. The encrypted originals stay in your library.",
                                            action: "Choose Export Location…", destructive: false) { choose(.export) }
                } label: { RowLabel("Export Without Encryption…", detail: "Makes a readable copy. Your encrypted originals stay here.", symbol: "lock.open", tint: Design.Topic.calm.color) }
                    .setting("backup.export")
            }
        }
        .task {
            let info = try? await model.vault.security()
            if current, !Task.isCancelled { Design.Motion.run { mainLibrary = info?.mainLibrary == true } }
        }
        .task(id: model.center.privateBackup) {
            guard let note = model.center.privateBackup else { since = nil; return }
            let found = try? await model.vault.added(after: note.began, session: session)
            if current, !Task.isCancelled { Design.Motion.run { since = found } }
        }
        .confirmation($question)
        .message("Private Library", $message)
        .sheet(item: $restoreSource, onDismiss: askAboutMissing) { source in
            PasscodeSheet(mode: .verify(title: "Restore Private Library"), restoreProgress: source.progress) { code, _ in
                let checked = try await model.prepareRestore(from: source.url, passcode: code, progress: source.progress, session: session)
                if checked.report.incomplete { incomplete = checked } else { try await model.replaceVault(with: checked, session: session) }
            }
        }
        .givesCornersWay(while: choosingFolder)
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            guard current else { return }
            switch result {
            case .success(let folder):
                switch folderPurpose {
                case .backup: chooseBackup(in: folder)
                case .restore: restoreSource = RestoreSource(url: folder)
                case .export: export(to: folder)
                }
            // Dismissing Files is not a failed backup.
            case .failure(let error): if (error as? CocoaError)?.code != .userCancelled { message = error.localizedDescription }
            }
        }
        .sheet(isPresented: $guide) { BackupGuide() }
    }

    private var last: some View {
        let note = model.center.privateBackup
        var detail = "No backup is recorded on this iPad. Make one to protect your files if this iPad is lost or damaged."
        if let note {
            detail = "In “" + note.folder + "”"
            if let since { detail += since.files == 0 ? ". Nothing new since then." : ". " + Format.count(since.files, "new file") + " since then (" + Format.bytes(since.bytes) + ")." }
        }
        return RowLabel("Last Backup", detail: detail, symbol: note == nil ? "externaldrive.badge.exclamationmark" : "externaldrive.badge.checkmark",
                        tint: note == nil ? Design.warning : Design.success, value: note.map { $0.began.formatted(date: .abbreviated, time: .omitted) } ?? "None Yet")
            .accessibilityIdentifier("settings.lastBackup")
    }

    private func askAboutMissing() {
        guard let checked = incomplete else { return }
        incomplete = nil
        guard current else { return }
        let names = checked.report.lists + checked.report.secondLists.map { $0 + " (second library)" }
        question = Confirmation("Restore without these items?",
                                message: "Missing or unreadable in this backup: " + names.joined(separator: ", ") + ". All library files were checked. Nothing has been replaced yet.",
                                action: "Restore the Rest") {
            Task {
                // A failure that comes after the library has closed is told by the app itself.
                do { try await model.replaceVault(with: checked, session: session) } catch { if current { message = error.localizedDescription } }
            }
        }
    }
    private func choose(_ purpose: FolderPurpose) {
        guard current else { return }
        folderPurpose = purpose
        choosingFolder = true
    }
    /// Where a backup of this library lies already, only what is new has to be written.
    private func chooseBackup(in parent: URL) {
        looking = true
        Task {
            defer { looking = false }
            let scope = parent.startAccessingSecurityScopedResource(); defer { if scope { parent.stopAccessingSecurityScopedResource() } }
            let earlier: VaultStore.BackupUpdate?
            do { earlier = try await model.vault.backupToUpdate(in: parent, session: session) }
            catch is CancellationError { return }
            catch { if current { message = error.localizedDescription }; return }
            guard current else { return }
            guard let earlier else { backUp(to: parent); return }
            var text = earlier.added == 0 ? "No new files to add." : Format.count(earlier.added, "new file") + " to add (" + Format.bytes(earlier.bytes) + ")."
            if earlier.removed > 0 { text += " " + Format.count(earlier.removed, "file") + " no longer in the library " + (earlier.removed == 1 ? "is" : "are") + " removed from the backup." }
            var ask = Confirmation("Update “" + earlier.folder.lastPathComponent + "”?", message: text + " Existing files are checked before the backup is updated.",
                                   action: "Update This Backup", destructive: false) { backUp(to: parent, updating: earlier) }
            // The backup's own folder was chosen: a new one does not belong into it.
            if earlier.folder != parent { ask.other = ("Make a New Backup", { backUp(to: parent) }) }
            question = ask
        }
    }
    private func backUp(to parent: URL, updating earlier: VaultStore.BackupUpdate? = nil, skipping approved: VaultStore.BackupListReview? = nil) {
        guard current else { return }
        // Light: what is imported or copied meanwhile need not wait for it, and belongs to the next backup.
        model.run(earlier == nil ? "Backing up library" : "Updating backup", symbol: "externaldrive.badge.plus", weight: .light, onError: { error in
            guard current else { return }
            if let review = error as? VaultStore.BackupListReview {
                // No job or key is held open while the owner decides. A changed list or a
                // different session cannot reuse this answer. Cancel leaves everything as is.
                question = Confirmation("Back up without these lists?",
                                        message: "Couldn’t read: " + review.lists.joined(separator: ", ") + (earlier == nil ? ". No backup was saved. Skip these lists for this copy only? Your library won’t change." : ". The backup was not changed. Update it and keep these lists as it has them?"),
                                        action: earlier == nil ? "Skip and Back Up" : "Update the Rest", destructive: false) {
                    backUp(to: parent, updating: earlier, skipping: review)
                }
            } else { message = error.localizedDescription }
        }) {
            guard current else { throw CancellationError() }
            let scope = parent.startAccessingSecurityScopedResource(); defer { if scope { parent.stopAccessingSecurityScopedResource() } }
            // Files are copied outside this task, where the current job is not known.
            let app = model, job = JobContext.job
            let began = Date()
            let progress: @Sendable (Int64, Int64) -> Void = { done, total in job?.report(CrossingProgress(bytesDone: done, bytesTotal: total, itemsDone: 0, itemsTotal: 0)) }
            let report = if let earlier { try await app.vault.updateBackup(earlier, skipping: approved, progress: progress) }
                else { try await app.vault.backup(into: parent, session: session, skipping: approved, progress: progress) }
            // Another library may be open by now: it must not take this for its own.
            guard current else { return }
            app.center.keepPrivateBackup(BackupNote(began: began, folder: report.folder.lastPathComponent), session: session)
            var text = report.updated.map { "Updated “\(report.folder.lastPathComponent)”: " + ($0 == 0 ? "no file had to be written" : Format.count($0, "file") + " written") + ", all others were checked. It opens with your passcode." }
                ?? "Saved “\(report.folder.lastPathComponent)”. Copied files were checked. It opens with your passcode."
            if !report.skippedLists.isEmpty { text += (report.updated == nil ? " Left out at your request: " : " Not updated at your request: ") + report.skippedLists.joined(separator: ", ") + "." }
            if !report.damaged.isEmpty {
                text += " " + Format.count(report.damaged.count, "file") + " in the library " + (report.damaged.count == 1 ? "is" : "are") + " damaged and could not be copied: " + report.damaged.prefix(5).joined(separator: ", ") + "."
            }
            message = text
        }
    }
    private func export(to parent: URL) {
        model.run("Exporting library", symbol: "lock.open", weight: .light, onError: { if current { message = $0.localizedDescription } }) {
            guard current else { throw CancellationError() }
            let scope = parent.startAccessingSecurityScopedResource(); defer { if scope { parent.stopAccessingSecurityScopedResource() } }
            let destination = parent.appendingPathComponent("File Manager Export " + UUID().uuidString.prefix(8), isDirectory: true)
            let app = model, job = JobContext.job
            try await app.vault.exportDecrypted(to: destination, session: session) { done, total in job?.report(done, total) }
            guard current else { return }
            message = "The whole library was copied without encryption to “" + destination.lastPathComponent + "”."
        }
    }
}

private struct BackupGuide: View {
    private let steps: [(symbol: String, title: String, text: String)] = [
        ("externaldrive.badge.plus", "Make One", "Choose Back Up Private Library and a folder outside the app, such as a USB drive. Copied files stay encrypted and are checked. If a list is damaged, you can skip it for this backup or cancel. A backup made while the main library is open also contains the second library. Choose the same place again to bring that backup up to date: only new files are written, and it can be restored even when an update was interrupted."),
        ("folder", "Or Copy It Yourself", "Lock the library, then copy the whole Documents/Private folder from Files or a computer. Changing single files in it can damage the library. Documents/Public is separate and not encrypted."),
        ("arrow.counterclockwise", "Bring It Back", "Open the main private library and choose Restore from a Backup. The backup is checked before anything is switched: with a damaged file it is refused, and when only a small list is damaged, such as the bookmarks, you are told which and asked first. On a fresh installation, restoring can also save files from a damaged backup."),
        ("desktopcomputer", "Without This iPad", "On Windows, choose the backup’s folder in File Manager Recovery and enter the passcode. Keep the passcode somewhere safe: nobody can reset it."),
        ("magnifyingglass", "Something Is Missing", "Passcode & Security → Find Lost Files puts back encrypted files that lost their record.")
    ]
    var body: some View {
        PanelSheet("How Backups Work", close: .done) {
            ScrollView {
                VStack(alignment: .leading, spacing: Design.Space.l) {
                    ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                        HStack(alignment: .top, spacing: Design.Space.m) {
                            SymbolTile(symbol: step.symbol)
                            VStack(alignment: .leading, spacing: Design.Space.xs) {
                                Text(step.title).font(.headline)
                                Text(step.text).foregroundStyle(.secondary)
                            }
                        }
                        .entrance(index)
                    }
                }
                .padding(Design.Space.xl)
            }
        }
    }
}
