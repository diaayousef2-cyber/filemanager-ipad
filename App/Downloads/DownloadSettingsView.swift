import SwiftUI
import FileManagerCore

/// Download settings: folders, sorting by kind, stream quality, speed and network.
struct DownloadSettingsView: View {
    @ObservedObject var center: DownloadCenter
    @EnvironmentObject private var app: AppModel
    @State private var choosing = false
    @State private var updating = false
    @State private var updateResult: String?

    var body: some View {
        Form {
            Section {
                Button { choosing = true } label: {
                    LabeledContent {
                        Text(folderName).foregroundStyle(.secondary)
                    } label: {
                        Label(center.vaultOpen ? "Private download folder" : "Download folder", systemImage: center.vaultOpen ? "lock.shield" : "folder")
                    }.frame(minHeight: Design.Size.touch)
                }
                .accessibilityIdentifier("downloads.folder")
                if center.vaultOpen ? center.vaultFolder?.id != nil : center.settings.publicFolder != "Downloads" {
                    Button("Use the Downloads Folder", systemImage: "arrow.uturn.backward") {
                        if center.vaultOpen { center.setVaultFolder(nil) } else { center.change { $0.publicFolder = "Downloads" } }
                    }
                }
                Toggle(isOn: binding(\.organizeByKind)) {
                    Label("Sort into folders by kind", systemImage: "square.grid.3x3.square")
                }.accessibilityIdentifier("downloads.organize")
            } header: { Text("Where Downloads Go") } footer: {
                Text(center.vaultOpen
                     ? "While the private library is open, everything you download is saved inside it, in this folder (made when needed)."
                     : "Sorting puts files into Videos, Music, Pictures, Documents, Compressed, Apps and General inside the download folder.")
            }
            Section {
                Toggle("Ask which quality to save", isOn: binding(\.askQuality))
                Picker("Preferred quality", selection: binding(\.quality)) {
                    ForEach(BrowserDownloadQuality.allCases) { Text($0.rawValue).tag($0) }
                }
                Picker("Subtitles", selection: binding(\.subtitles)) {
                    ForEach(DownloadSettings.Subtitles.allCases) { Text($0.rawValue).tag($0) }
                }
            } header: { Text("Videos and Streams") } footer: {
                Text("Streams are saved as one MP4 file that plays and seeks anywhere, with subtitles beside it. “Best available” keeps the highest quality, so you never need to download a video again.")
            }
            Section {
                Button(action: update) {
                    HStack {
                        Label("Update yt-dlp and gallery-dl", systemImage: "arrow.triangle.2.circlepath")
                        if updating { Spacer(); ProgressView() }
                    }.frame(minHeight: Design.Size.touch)
                }.disabled(updating).accessibilityIdentifier("downloads.updateDetection")
                if let updateResult { Text(updateResult).font(.subheadline).foregroundStyle(.secondary) }
            } header: { Text("Advanced Detection") } footer: {
                Text("Finds videos the page does not show openly, when you ask for it in Detected Media. Update it when a site stops working.")
            }
            Section {
                Stepper("Downloads at once: \(center.settings.activeDownloads)", value: binding(\.activeDownloads), in: 1...6)
                Stepper("Connections per download: \(center.settings.connections)", value: binding(\.connections), in: 1...16)
                Toggle("Use cellular data", isOn: binding(\.cellular))
            } header: { Text("Speed and Network") } footer: {
                Text("More connections are faster on most servers; some servers limit them, and the app then uses fewer by itself. Interrupted downloads continue where they stopped. With cellular data off, downloads wait for Wi-Fi; personal hotspots count as cellular.")
            }
            Section {
                Toggle("Notify when a download finishes", isOn: binding(\.notifyWhenDone))
            } footer: { Text(center.vaultOpen ? "Only while the app is in the background. Private downloads never show their names." : "Only while the app is in the background.") }
        }
        .appNavigationTitle("Download Settings")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $choosing) {
            DestinationPicker(request: DestinationRequest(items: [], mode: .choose) { target in
                switch target {
                case .publicFolder(let path): center.change { $0.publicFolder = path.isEmpty ? "Downloads" : path }
                case .vaultFolder(let id): center.setVaultFolder(id)
                }
            }, model: app)
        }
    }

    private func update() {
        updating = true; updateResult = nil
        Task {
            defer { updating = false }
            do {
                let result = try await MediaExtractor.shared.update()
                updateResult = result.changed ? "Updated to yt-dlp \(result.version)." : "yt-dlp \(result.version) is the newest version."
            } catch { updateResult = error.localizedDescription }
        }
    }

    private var folderName: String {
        if center.vaultOpen { return center.vaultFolder?.name ?? "Downloads" }
        return center.settings.publicFolder.split(separator: "/").joined(separator: " › ")
    }

    private func binding<Value>(_ key: WritableKeyPath<DownloadSettings, Value>) -> Binding<Value> {
        Binding(get: { center.settings[keyPath: key] }, set: { value in center.change { $0[keyPath: key] = value } })
    }
}
