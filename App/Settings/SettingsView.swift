import SwiftUI
import FileManagerCore

/// Settings: a page of groups, each row saying what is chosen, and a search over every setting.
struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @State private var query = ""
    private let appearance = AppearanceStore.shared

    var body: some View {
        Form {
            if query.trimmingCharacters(in: .whitespaces).isEmpty { groups } else { results }
        }
        .readableColumn()
        .motion(value: query)
        .scrollDismissesKeyboard(.immediately)
        .appNavigationTitle("Settings")
        .searchable(text: $query, prompt: "Search Settings")
    }

    @ViewBuilder private var groups: some View {
        @Bindable var model = model
        Section {
            link(.appearance, value: appearance.mode == .system ? appearance.accent.title : appearance.mode.title + ", " + appearance.accent.title)
            link(.files, value: "\(Int(model.tileSize)) pt")
        }
        Section {
            link(.playback, value: model.muteAllMedia ? "Muted" : nil)
            link(.downloads, value: nil)
        }
        Section {
            link(.storage, value: nil)
            link(.duplicates, value: nil)
        }
        if model.inVault, model.privateAlbumSession != nil {
            Section("Private Library") {
                link(.security, value: model.privacyTimeout.title)
                link(.backup, value: nil)
            }
        }
        Section {
            Toggle(isOn: $model.hardwareMonitor) {
                RowLabel("Show Hardware Monitor", detail: "Processor, memory and heat in a corner of the screen.", symbol: "gauge.with.dots.needle.33percent", tint: .cyan)
            }
            .accessibilityIdentifier("settings.monitor")
            link(.device, value: nil)
        } footer: {
            Text("File Manager " + AppVersion.text).frame(maxWidth: .infinity).padding(.top, Design.Space.l)
        }
    }
    private func link(_ page: SettingsPage, value: String?) -> some View {
        NavigationLink { SettingsPageView(page: page) } label: { RowLabel(page.title, symbol: page.symbol, tint: page.tint, value: value) }
            .accessibilityIdentifier(page == .device ? "settings.diagnostics" : "settings." + page.rawValue)
    }

    @ViewBuilder private var results: some View {
        let found = SettingsEntry.search(query, inLibrary: model.inVault)
        if found.isEmpty { NoResults(query: query).listRowBackground(Color.clear) }
        else {
            Section {
                ForEach(found) { entry in
                    NavigationLink { SettingsPageView(page: entry.page).environment(\.soughtSetting, entry.id) } label: {
                        RowLabel(entry.title, detail: entry.page.title == entry.title ? nil : entry.page.title, symbol: entry.page.symbol, tint: entry.page.tint)
                    }
                }
            }
        }
    }
}

/// A page of Settings by name.
struct SettingsPageView: View {
    @EnvironmentObject private var model: AppModel
    let page: SettingsPage
    var body: some View {
        switch page {
        case .appearance: AppearanceSettings()
        case .files: FileSettings()
        case .playback: PlaybackSettings()
        case .downloads: DownloadSettingsView(center: model.downloads)
        case .storage: StorageSettings()
        case .duplicates: DuplicateFinderView()
        case .security: PrivatePage { SecuritySettingsView(session: $0) }
        case .backup: PrivatePage { BackupSettings(session: $0) }
        case .device: DiagnosticsView()
        }
    }
}

/// Gives delayed file pickers, alerts and passcode prompts immutable ownership of the unlock they came from;
/// a new Settings tree must never adopt an old reply.
private struct PrivatePage<Content: View>: View {
    @EnvironmentObject private var model: AppModel
    @ViewBuilder let content: (UUID) -> Content
    var body: some View {
        if model.inVault, let session = model.privateAlbumSession { content(session).id(session) }
    }
}

enum AppVersion {
    static var text: String { value("CFBundleShortVersionString") + " (" + value("CFBundleVersion") + ")" }
    static var short: String { value("CFBundleShortVersionString") }
    private static func value(_ key: String) -> String { Bundle.main.object(forInfoDictionaryKey: key) as? String ?? "?" }
}

// MARK: Pages

private struct SoughtSettingKey: EnvironmentKey { static let defaultValue: String? = nil }
extension EnvironmentValues {
    /// The row a search led to: its page scrolls there and lights it up for a moment.
    var soughtSetting: String? { get { self[SoughtSettingKey.self] } set { self[SoughtSettingKey.self] = newValue } }
}

/// The frame of a settings page.
struct SettingsForm<Content: View>: View {
    private let title: String
    private let content: Content
    @Environment(\.soughtSetting) private var sought
    init(_ title: String, @ViewBuilder content: () -> Content) { self.title = title; self.content = content() }
    var body: some View {
        ScrollViewReader { reader in
            Form { content }
                .readableColumn()
                .task {
                    guard let sought else { return }
                    // Once the page has arrived.
                    do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
                    Design.Motion.run { reader.scrollTo(sought, anchor: .center) }
                }
        }
        .appNavigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct SettingRow: ViewModifier {
    let id: String
    @State private var lit = false
    @Environment(\.soughtSetting) private var sought
    func body(content: Content) -> some View {
        content.id(id)
            .listRowBackground(ZStack { Design.panel; Design.accent.opacity(lit ? 0.22 : 0) })
            .task {
                guard sought == id else { return }
                do {
                    try await Task.sleep(for: .milliseconds(650))
                    withAnimation(Design.Motion.progress) { lit = true }
                    try await Task.sleep(for: .milliseconds(1100))
                    withAnimation(Design.Motion.progress) { lit = false }
                } catch { lit = false }
            }
    }
}
extension View {
    /// Names a row for the search (`SettingsEntry.id`).
    func setting(_ id: String) -> some View { modifier(SettingRow(id: id)) }
}
