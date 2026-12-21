import SwiftUI
import UniformTypeIdentifiers
import FileManagerCore

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        Form {
            Section("Browsing") {
                Toggle("Mute all media", isOn: $model.muteAllMedia)
                Toggle("Show file extensions", isOn: $model.showExtensions)
                Toggle("Ask before moving items to Recently Deleted", isOn: $model.confirmDeletion)
                Slider(value: $model.tileSize, in: 100...320, step: 20) { Text("Thumbnail size") }
                LabeledContent("Thumbnail size", value: "\(Int(model.tileSize)) pt")
                Toggle("Names on photos and videos", isOn: Binding(get: { !model.hideNames }, set: { model.hideNames = !$0 }))
                Toggle("Group by kind", isOn: $model.groupByKind)
                NavigationLink { KindOrderEditor() } label: { LabeledContent("Kind order", value: model.kindOrder.kinds.prefix(3).map(\.groupTitle).joined(separator: ", ") + "…") }
                Toggle("Large video tiles", isOn: $model.largeVideoTiles)
                Text("Touch and hold a photo, video or folder and choose Thumbnail to set its cover. Videos can use a still frame or a live loop.").font(.caption).foregroundStyle(.secondary)
            }
            ThumbnailCacheSection()
            MediaSettingsSection()
            Section("Library Tools") {
                NavigationLink { DuplicateFinderView() } label: { Label("Find Duplicates", systemImage: "doc.on.doc.magnifyingglass") }
            }
            if model.inVault, let session = model.privateAlbumSession {
                PrivateLibrarySettings(session: session).id(session)
            }
            Section("Browser") {
                if !model.inVault || model.privateBrowser != nil {
                    NavigationLink(destination: PopupManager(model: model.activeBrowser, globalOnly: true)) {
                        Label("Global Pop-up Rules", systemImage: "macwindow.badge.plus")
                    }
                }
            }
            Section {
                Toggle("Show Hardware Monitor", isOn: $model.hardwareMonitor)
            } header: { Text("Performance") } footer: {
                Text("Shows this app’s CPU (100% per core), memory footprint and iPad thermal state across screens. Samples every two seconds while visible. Nothing is logged.")
            }
            Section("About") {
                LabeledContent("File Manager", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown")
                NavigationLink { DiagnosticsView() } label: { Label("Device Capabilities", systemImage: "stethoscope") }
                    .accessibilityIdentifier("settings.diagnostics")
                Text("Built for iPad. No analytics, account, or server. Websites and downloads connect directly to the addresses you open.").font(.caption).foregroundStyle(.secondary)
            }
        }.navigationTitle("Settings")
    }
}

/// Give delayed file pickers, alerts and passcode prompts immutable ownership of
/// the unlock they came from; a new Settings tree must never adopt an old reply.
private struct PrivateLibrarySettings: View {
    @EnvironmentObject private var model: AppModel
    let session: UUID
    private var current: Bool { model.inVault && model.privateAlbumSession == session }
    @State private var instructions = false
    @State private var libraryMessage: String?
    private enum FolderPurpose { case backup, restore, export }
    @State private var folderPurpose: FolderPurpose = .backup
    @State private var choosingFolder = false
    @State private var confirmExport = false
    @State private var mainLibrary = false
    @State private var confirmRestore = false
    @State private var restoreSource: RestoreSource?
    private struct RestoreSource: Identifiable {
        let id = UUID()
        let url: URL
        let progress = Progress(totalUnitCount: -1)
    }
    var body: some View {
        Section {
            NavigationLink { SecuritySettingsView(session: session) } label: { Label("Passcode & Security", systemImage: "lock.shield") }
                .accessibilityIdentifier("settings.security")
            Button("Back Up Private Library…", systemImage: "externaldrive.badge.plus") { choose(.backup) }
                .accessibilityIdentifier("settings.backup")
            if mainLibrary {
                Button("Restore from a Backup…", systemImage: "arrow.counterclockwise", role: .destructive) { confirmRestore = true }
                    .accessibilityIdentifier("settings.restore")
            }
            Button("Backup & Recovery Guide", systemImage: "questionmark.circle") { instructions = true }
            Button("Export Entire Library Without Encryption…", systemImage: "lock.open") { confirmExport = true }
        } header: { Text("Private Library") } footer: {
            Text("A backup stays encrypted. It opens with your passcode on any iPad and in the Windows recovery tool.")
        }
        .task {
            let info = try? await model.vault.security()
            if current, !Task.isCancelled { mainLibrary = info?.mainLibrary == true }
        }
        .alert("Reset both private libraries?", isPresented: $confirmRestore) {
            Button("Choose Backup…", role: .destructive) { choose(.restore) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Restoring replaces everything in both private libraries, including files, Recently Deleted, passcodes and unfinished transfers. This cannot be undone. Public files and app preferences stay. Keep a separate backup first. Enough free space for the restored copy is required.")
        }
        .sheet(item: $restoreSource) { source in
            PasscodeSheet(mode: .verify(title: "Restore Private Library"), restoreProgress: source.progress) { code, _ in
                try await model.replaceVault(from: source.url, passcode: code, progress: source.progress, session: session)
            }
        }
        .confirmationDialog("Create an unencrypted copy of the entire library?", isPresented: $confirmExport, titleVisibility: .visible) {
            Button("Choose export location") { choose(.export) }
        } message: { Text("Every file and folder will be copied to a new folder you choose. The exported files will be readable without a passcode. The encrypted originals stay in your library.") }
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            guard current else { return }
            do {
                let folder = try result.get()
                switch folderPurpose {
                case .backup: backUp(to: folder)
                case .restore: restoreSource = RestoreSource(url: folder)
                case .export: export(to: folder)
                }
            } catch let error as CocoaError where error.code == .userCancelled {
                // Dismissing Files is not a failed backup.
            } catch { libraryMessage = error.localizedDescription }
        }
        .alert("Private Library", isPresented: Binding(get: { libraryMessage != nil }, set: { if !$0 { libraryMessage = nil } })) { Button("OK") { libraryMessage = nil } } message: { Text(libraryMessage ?? "") }
        .sheet(isPresented: $instructions) {
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        Image(systemName: "externaldrive.badge.checkmark").font(.system(size: 44)).foregroundStyle(Design.accent)
                        Text("A backup you can carry.").font(.largeTitle.bold())
                        Text("Choose Back Up Private Library and pick a folder outside the app, such as a USB drive. File Manager copies the library still encrypted and checks every chunk while copying. A backup made while the main library is open also contains the second library.")
                        Text("Lock the private library before copying Documents/Private from Files or a computer. Copy the whole folder. Changing individual files can damage the library. Documents/Public is unencrypted and separate.")
                        Text("To replace an existing library, open the main private library and choose Restore from a Backup in Settings. Both private libraries will be reset. The app checks the backup before switching and rejects incomplete backups. On a fresh installation, restore can also salvage files from a damaged backup.")
                        Text("Save the backup passcode separately. On Windows, choose the backup’s Index or Private folder in File Manager Recovery and enter the passcode.")
                        Text("Passcode & Security → Find Lost Files checks for encrypted files missing from the inventory.").font(.callout).foregroundStyle(.secondary)
                    }.padding(28)
                }.navigationTitle("Backup & Recovery").toolbar { Button("Done") { instructions = false } }
            }
        }
    }
    private func choose(_ purpose: FolderPurpose) {
        guard current else { return }
        folderPurpose = purpose
        choosingFolder = true
    }
    private func backUp(to parent: URL) {
        model.run("Backing up library", onError: { if current { libraryMessage = $0.localizedDescription } }) {
            guard current else { throw CancellationError() }
            let scope = parent.startAccessingSecurityScopedResource(); defer { if scope { parent.stopAccessingSecurityScopedResource() } }
            let app = model
            let report = try await app.vault.backup(into: parent, session: session) { done, total in app.report(Int(done / 1_048_576), Int(total / 1_048_576)) }
            guard current else { return }
            var text = "Saved “\(report.folder.lastPathComponent)”. Every chunk was checked while copying. It opens with your passcode."
            if !report.damaged.isEmpty {
                text += " " + AppModel.count(report.damaged.count, "file") + " in the library " + (report.damaged.count == 1 ? "is" : "are") + " damaged and could not be copied: " + report.damaged.prefix(5).joined(separator: ", ") + "."
            }
            libraryMessage = text
        }
    }
    private func export(to parent: URL) {
        model.run("Exporting library", onError: { if current { libraryMessage = $0.localizedDescription } }) {
            guard current else { throw CancellationError() }
            let scope = parent.startAccessingSecurityScopedResource(); defer { if scope { parent.stopAccessingSecurityScopedResource() } }
            let destination = parent.appendingPathComponent("File Manager Export " + UUID().uuidString.prefix(8), isDirectory: true)
            let app = model
            try await app.vault.exportDecrypted(to: destination, session: session) { done, total in app.report(done, total) }
            guard current else { return }
            libraryMessage = "The complete decrypted library was exported to " + destination.lastPathComponent + "."
        }
    }
}

/// The rendered thumbnails on disk: their size, and a way to make them all again. Choices made
/// in the thumbnail editor live with the files and are kept.
private struct ThumbnailCacheSection: View {
    @State private var size: Int64?
    @State private var clearing = false
    @State private var measuring = false
    @State private var confirm = false
    var body: some View {
        Section {
            LabeledContent("Thumbnail cache") {
                if let size { Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)).monospacedDigit() }
                else if measuring { ProgressView().controlSize(.small) }
                else {
                    Button("Calculate Size") {
                        measuring = true
                        Task { size = await ThumbnailLoader.shared.diskSize(); measuring = false }
                    }.disabled(clearing).accessibilityIdentifier("settings.measureThumbnailCache")
                }
            }
            Button("Clear Thumbnail Cache", systemImage: "photo.stack", role: .destructive) { confirm = true }
                .disabled(clearing || measuring)
                .confirmationDialog("Clear the thumbnail cache?", isPresented: $confirm, titleVisibility: .visible) {
                    Button("Clear Thumbnail Cache", role: .destructive) {
                        clearing = true
                        Task { await ThumbnailLoader.shared.clearDisk(); size = nil; clearing = false }
                    }
                } message: { Text("Thumbnails are made again as they appear. Your chosen frames, crops and live thumbnails are kept.") }
        } header: { Text("Thumbnails") } footer: {
            Text("Small square pictures of your photos, videos and documents, kept on disk so folders open with their pictures at once. Private thumbnails are encrypted. Cache hits do not write files. When the cache grows beyond its limit, less recently used images are removed.")
        }
    }
}

/// Player options. Private media stays inside the app's window by default: on the Lock Screen
/// it shows only as "File Manager" and Picture in Picture is off.
private struct MediaSettingsSection: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage(MediaSession.privateDetailsKey) private var privateDetails = false
    @AppStorage(PlaybackController.privatePictureInPictureKey) private var privatePictureInPicture = false
    @AppStorage(PlaybackController.privateAirPlayKey) private var privateAirPlay = false
    @AppStorage(PlaybackController.preferVLCKey) private var preferVLC = false
    @AppStorage(PlaybackController.seamlessVLCKey) private var seamlessVLC = true
    @AppStorage(PlaybackController.seamlessEditedKey) private var seamlessEdited = false
    @AppStorage("subtitleSize") private var subtitleSize = 1.0
    @AppStorage("subtitleBackground") private var subtitleBackground = true
    @AppStorage("subtitleYellow") private var subtitleYellow = false
    @AppStorage("showRemainingTime") private var remaining = false
    @AppStorage(ResumeCenter.autoResumeKey) private var autoResume = true
    @AppStorage(PreviewWorkspace.defaultRepeatKey) private var defaultRepeat = PlaybackRepeat.off
    @AppStorage(PreviewWorkspace.defaultPlayNextKey) private var defaultPlayNext = true
    @AppStorage(PreviewWorkspace.defaultShuffleKey) private var defaultShuffle = false
    @ObservedObject private var resume = ResumeCenter.shared
    var body: some View {
        Section {
            // Private-media options exist only inside the private library: the public area never hints at one.
            if model.inVault {
                Toggle("Show private media on the Lock Screen", isOn: $privateDetails)
                Toggle("System Picture in Picture for private media", isOn: $privatePictureInPicture)
                Toggle("AirPlay for private media", isOn: $privateAirPlay)
            }
            Toggle("Always use VLC", isOn: $preferVLC)
            Toggle("Seamless VLC loops", isOn: $seamlessVLC)
                .onChange(of: seamlessVLC) { _, _ in MediaSession.shared.refreshLoops(vlc: true) }
            Toggle("Seamless loops for edited videos", isOn: $seamlessEdited)
                .onChange(of: seamlessEdited) { _, _ in MediaSession.shared.refreshLoops(vlc: false) }
            Toggle("Resume where I left off", isOn: $autoResume)
            Picker("Repeat", selection: $defaultRepeat) { ForEach(PlaybackRepeat.allCases, id: \.self) { Text($0.title).tag($0) } }
            Toggle("Play next", isOn: $defaultPlayNext)
            if defaultPlayNext { Toggle("Shuffle", isOn: $defaultShuffle) }
            Toggle("Show time remaining", isOn: $remaining)
            LabeledContent("Subtitle size", value: subtitleSize.formatted(.percent.precision(.fractionLength(0))))
            Slider(value: $subtitleSize, in: 0.6...2.2, step: 0.1) { Text("Subtitle size") }
            Toggle("Subtitle background box", isOn: $subtitleBackground)
            Toggle("Yellow subtitles", isOn: $subtitleYellow)
            let count = resume.recent(privateLibrary: model.inVault, limit: ResumeBook.capacity).count
            Button("Forget \(count) Playback Positions", systemImage: "clock.badge.xmark", role: .destructive) { resume.forgetAll(privateLibrary: model.inVault) }
                .disabled(count == 0)
        } header: { Text("Media") } footer: {
            Text((model.inVault ? "Videos and audio longer than two minutes continue where you stopped. Private positions are encrypted inside the private library. " : "Videos and audio longer than two minutes continue where you stopped. ") + "Always use VLC plays every video and audio file with VLC (more formats; no system Picture in Picture, AirPlay or saved frames); the player's menu switches a file back to Apple's decoder when it can play it. Seamless VLC loops play compatible short MP4/MOV clips through one continuous memory-backed VLC timeline, without seeking at each repeat. Unsupported short clips use VLC's own loop (a brief seek pause is possible). Other loops prepare a second decoder at the loop's start, at most four at a time. Muted clips can use the continuous video-only path when their audio cannot be repeated exactly; turning sound on restores the original media. Off, VLC loops jump back instead, with a short pause. Apple's decoder loops without a pause. Videos edited after recording (trimmed in Photos, slow motion) loop by jumping back, with a short pause; Seamless loops for edited videos loops them without one, but on some of them the picture can stall while the time runs on. Hold the A–B button to fine-tune the loop's edges. " + (model.inVault ? "With AirPlay off, private media never shows the AirPlay button or plays on another screen. " : "") + "New media start with the repeat, Play Next and shuffle chosen here; each player's repeat menu changes them for that item. With Play Next off, media stop at their end (or play again when repeating); pictures never stop. In the player: hold for 2×, double-tap a side to skip, swipe across to seek (slower higher up), two fingers to zoom and move, flick down to close, or pull down and let go to make a picture.")
        }
    }
}
