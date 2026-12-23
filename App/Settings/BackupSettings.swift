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

    var body: some View {
        SettingsForm("Backup & Recovery") {
            Section {
                Button { choose(.backup) } label: { RowLabel("Back Up Private Library…", detail: "Choose a folder outside the app, such as a USB drive.", symbol: "externaldrive.badge.plus") }
                    .accessibilityIdentifier("settings.backup").setting("settings.backup")
                if mainLibrary {
                    Button {
                        question = Confirmation("Reset both private libraries?",
                                                message: "Restoring replaces everything in both private libraries, including files, Recently Deleted, passcodes and unfinished transfers. This cannot be undone. Public files and app preferences stay. Keep a separate backup first. Enough free space for the restored copy is required.",
                                                action: "Choose Backup…") { choose(.restore) }
                    } label: { RowLabel("Restore from a Backup…", detail: "Replaces what is in the library now.", symbol: "arrow.counterclockwise", destructive: true) }
                        .accessibilityIdentifier("settings.restore").setting("settings.restore")
                }
                Button { guide = true } label: { RowLabel("How Backups Work", symbol: "questionmark", tint: .gray) }
            } footer: { Text("A backup stays encrypted. It opens with your passcode on any iPad and in the Windows recovery tool.") }
            Section {
                Button {
                    question = Confirmation("Create an unencrypted copy of the entire library?",
                                            message: "Every file and folder is copied to a new folder you choose, readable without a passcode. The encrypted originals stay in your library.",
                                            action: "Choose Export Location…", destructive: false) { choose(.export) }
                } label: { RowLabel("Export Without Encryption…", symbol: "lock.open", tint: .gray) }
                    .setting("backup.export")
            }
        }
        .task {
            let info = try? await model.vault.security()
            if current, !Task.isCancelled { withAnimation(Design.Motion.resolved(Design.Motion.move)) { mainLibrary = info?.mainLibrary == true } }
        }
        .confirmation($question)
        .message("Private Library", $message)
        .sheet(item: $restoreSource) { source in
            PasscodeSheet(mode: .verify(title: "Restore Private Library"), restoreProgress: source.progress) { code, _ in
                try await model.replaceVault(from: source.url, passcode: code, progress: source.progress, session: session)
            }
        }
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            guard current else { return }
            switch result {
            case .success(let folder):
                switch folderPurpose {
                case .backup: backUp(to: folder)
                case .restore: restoreSource = RestoreSource(url: folder)
                case .export: export(to: folder)
                }
            // Dismissing Files is not a failed backup.
            case .failure(let error): if (error as? CocoaError)?.code != .userCancelled { message = error.localizedDescription }
            }
        }
        .sheet(isPresented: $guide) { BackupGuide() }
    }

    private func choose(_ purpose: FolderPurpose) {
        guard current else { return }
        folderPurpose = purpose
        choosingFolder = true
    }
    private func backUp(to parent: URL) {
        model.run("Backing up library", symbol: "externaldrive.badge.plus", onError: { if current { message = $0.localizedDescription } }) {
            guard current else { throw CancellationError() }
            let scope = parent.startAccessingSecurityScopedResource(); defer { if scope { parent.stopAccessingSecurityScopedResource() } }
            // Files are copied outside this task, where the current job is not known.
            let app = model, job = JobContext.job
            let report = try await app.vault.backup(into: parent, session: session) { done, total in job?.report(Int(done / 1_048_576), Int(total / 1_048_576)) }
            guard current else { return }
            var text = "Saved “\(report.folder.lastPathComponent)”. Every chunk was checked while copying. It opens with your passcode."
            if !report.damaged.isEmpty {
                text += " " + Format.count(report.damaged.count, "file") + " in the library " + (report.damaged.count == 1 ? "is" : "are") + " damaged and could not be copied: " + report.damaged.prefix(5).joined(separator: ", ") + "."
            }
            message = text
        }
    }
    private func export(to parent: URL) {
        model.run("Exporting library", symbol: "lock.open", onError: { if current { message = $0.localizedDescription } }) {
            guard current else { throw CancellationError() }
            let scope = parent.startAccessingSecurityScopedResource(); defer { if scope { parent.stopAccessingSecurityScopedResource() } }
            let destination = parent.appendingPathComponent("File Manager Export " + UUID().uuidString.prefix(8), isDirectory: true)
            let app = model, job = JobContext.job
            try await app.vault.exportDecrypted(to: destination, session: session) { done, total in job?.report(done, total) }
            guard current else { return }
            message = "The complete decrypted library was exported to " + destination.lastPathComponent + "."
        }
    }
}

private struct BackupGuide: View {
    private let steps: [(symbol: String, title: String, text: String)] = [
        ("externaldrive.badge.plus", "Make one", "Choose Back Up Private Library and a folder outside the app, such as a USB drive. The library is copied still encrypted, and every chunk is checked while copying. A backup made while the main library is open also contains the second library."),
        ("folder", "Or copy it yourself", "Lock the library, then copy the whole Documents/Private folder from Files or a computer. Changing single files in it can damage the library. Documents/Public is separate and not encrypted."),
        ("arrow.counterclockwise", "Bring it back", "Open the main private library and choose Restore from a Backup. The backup is checked before anything is switched; an incomplete one is refused. On a fresh installation, restoring can also save files from a damaged backup."),
        ("desktopcomputer", "Without this iPad", "On Windows, choose the backup’s folder in File Manager Recovery and enter the passcode. Keep the passcode somewhere safe: nobody can reset it."),
        ("magnifyingglass", "Something is missing", "Passcode & Security → Find Lost Files puts back encrypted files that lost their record.")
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
