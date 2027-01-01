import SwiftUI
import UIKit
import FileManagerCore

/// Settings: a tile for every page, each showing in a small living picture what is chosen or going on there, and a
/// search over every setting.
struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @State private var query = ""
    @State private var availableWidth: CGFloat = 0
    @Namespace private var space
    private var searching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }
    // Leave the title and corner controls room in a narrow, side-by-side pane.
    private var searchWidth: CGFloat { min(240, max(112, availableWidth - 280)) }

    var body: some View {
        @Bindable var model = model
        // Keep the home scroll position and its tiles mounted while showing the results.
        // The toolbar owns its own stable text editor, independent of these content changes.
        tiles
            .opacity(searching ? 0 : 1)
            .allowsHitTesting(!searching)
            .accessibilityHidden(searching)
            .transformEnvironment(\.thumbnailPlaybackVisible) { if searching { $0 = false } }
            .overlay {
                if searching { SettingsResults(query: query).transition(.opacity) }
            }
            .motion(Design.Motion.fade, value: searching)
            .pageBackground()
            .scrollDismissesKeyboard(.interactively)
            .appNavigationTitle("Settings") {
                ToolbarItem(placement: .topBarTrailing) {
                    SettingsSearchField(query: $query)
                        .frame(width: searchWidth, height: 44)
                }.sharedBackgroundVisibility(.hidden)
            }
            .navigationBarTitleDisplayMode(.inline)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { availableWidth = $0 }
            .navigationDestination(item: $model.settingsPage) { page in SettingsPageView(page: page).zooms(from: page, in: space) }
    }

    private var tiles: some View {
        ScrollView {
            VStack(spacing: Design.Space.m) {
                FilledGrid(minimum: 250) { group([.appearance, .files, .playback, .downloads, .storage, .duplicates], from: 0) }
                if model.inVault, model.privateAlbumSession != nil {
                    CardHeading("Private Library", symbol: "lock.fill").frame(maxWidth: .infinity, alignment: .leading).padding(.top, Design.Space.s).entrance(6)
                    FilledGrid(minimum: 250) { group([.security, .backup], from: 6) }
                }
                device.entrance(8)
                Text("File Manager " + AppVersion.text).font(.footnote).foregroundStyle(.secondary).padding(.top, Design.Space.l)
            }
            .padding(.horizontal, Design.Space.l).padding(.top, Design.Space.s).padding(.bottom, Design.Space.xxl)
            .frame(maxWidth: 1060).frame(maxWidth: .infinity)
        }
    }
    private func group(_ pages: [SettingsPage], from first: Int) -> some View {
        ForEach(Array(pages.enumerated()), id: \.element) { index, page in
            Button { model.settingsPage = page } label: { SettingsTile(page: page) }
                .buttonStyle(.pressCard).hovers(.lift, radius: Design.Radius.card)
                .zoomSource(page, in: space, radius: Design.Radius.card)
                .accessibilityIdentifier("settings." + page.rawValue)
                .entrance(first + index)
        }
    }
    private var device: some View {
        Card {
            MonitorSwitch()
            Divider()
            TouchesSwitch()
            Divider()
            Button { model.settingsPage = .device } label: {
                HStack {
                    RowLabel(SettingsPage.device.title, symbol: SettingsPage.device.symbol, tint: SettingsPage.device.tint)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.pressCard).accessibilityIdentifier("settings.diagnostics")
        }
    }
}

/// A native search field owned by Settings rather than a transient search presentation.
/// Clearing its text must not end editing just because the results disappear.
private struct SettingsSearchField: UIViewRepresentable {
    @Binding var query: String

    func makeCoordinator() -> Coordinator { Coordinator(query: $query) }

    func makeUIView(context: Context) -> Field {
        let field = Field(frame: .zero)
        field.placeholder = "Search Settings"
        field.accessibilityLabel = "Search Settings"
        field.accessibilityTraits.insert(.searchField)
        field.clearButtonMode = .always
        field.returnKeyType = .search
        field.autocapitalizationType = .none
        field.font = .preferredFont(forTextStyle: .body)
        field.adjustsFontForContentSizeCategory = true
        field.tintColor = UIColor(Design.accent)
        field.delegate = context.coordinator
        field.addTarget(context.coordinator, action: #selector(Coordinator.edited(_:)), for: .editingChanged)
        return field
    }

    func updateUIView(_ field: Field, context: Context) {
        context.coordinator.query = $query
        // An ordinary query/result update must neither replace the field nor re-request focus.
        // In particular don't set its text over an in-progress marked (IME) composition.
        if field.markedTextRange == nil, field.text != query { field.text = query }
    }

    static func dismantleUIView(_ field: Field, coordinator: Coordinator) {
        field.delegate = nil
        field.removeTarget(coordinator, action: #selector(Coordinator.edited(_:)), for: .editingChanged)
        if field.isFirstResponder { field.resignFirstResponder() }
    }

    @MainActor final class Coordinator: NSObject, UITextFieldDelegate {
        var query: Binding<String>
        init(query: Binding<String>) { self.query = query }

        @objc func edited(_ field: UITextField) {
            let text = field.text ?? ""
            if query.wrappedValue != text { query.wrappedValue = text }
        }

        func textFieldShouldClear(_ textField: UITextField) -> Bool {
            // The actual Clear button changes the existing editor, without submitting
            // the query, dismissing the keyboard or beginning a new editing session.
            textField.text = ""
            edited(textField)
            return false
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            edited(textField)
            textField.resignFirstResponder()
            return false
        }
    }

    final class Field: UISearchTextField {
        override var keyCommands: [UIKeyCommand]? {
            guard isFirstResponder else { return super.keyCommands }
            return (super.keyCommands ?? []) + [UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(endSearchEditing))]
        }
        @objc private func endSearchEditing() { resignFirstResponder() }
    }
}

private struct MonitorSwitch: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        @Bindable var model = model
        Toggle(isOn: $model.hardwareMonitor) {
            RowLabel("Hardware Monitor", detail: "Processor, memory and heat in a corner of the screen.", symbol: "gauge.with.dots.needle.33percent", tint: Design.Topic.web.color)
        }
        .accessibilityIdentifier(SettingsEntry.monitor)
    }
}
private struct TouchesSwitch: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        @Bindable var model = model
        Toggle(isOn: $model.showTouches) {
            RowLabel("Show Touches", detail: "A dot under every finger, for screen recordings.", symbol: "hand.tap", tint: Design.Topic.web.color)
        }
        .accessibilityIdentifier(SettingsEntry.touches)
    }
}

private struct SettingsResults: View {
    @EnvironmentObject private var model: AppModel
    let query: String
    var body: some View {
        let found = SettingsEntry.search(query, inLibrary: model.inVault)
        if found.isEmpty { NoResults(query: query) }
        else {
            CardList {
                ForEach(found) { entry in
                    if entry.id == SettingsEntry.monitor { MonitorSwitch() } else if entry.id == SettingsEntry.touches { TouchesSwitch() } else { NavigationLink { SettingsPageView(page: entry.page).environment(\.soughtSetting, entry.id) } label: {
                        RowLabel(entry.title, detail: entry.page.title == entry.title ? nil : entry.page.title, symbol: entry.page.symbol, tint: entry.page.tint)
                    } }
                }
            }
            .readableColumn()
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
        case .storage: StorageSettings().id(model.presentationID).id(model.inVault)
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
    static var text: String { value("CFBundleShortVersionString") }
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
    private let page: SettingsPage?
    private let content: Content
    @Environment(\.soughtSetting) private var sought
    /// The badges of its rows take the color of its topic.
    private var tint: Color? { page?.tint }
    /// `page` where the title is not the name of its tile.
    init(_ title: String, page: SettingsPage? = nil, @ViewBuilder content: () -> Content) {
        self.title = title; self.page = page ?? SettingsPage.allCases.first { $0.title == title }; self.content = content()
    }
    var body: some View {
        ScrollViewReader { reader in
            CardForm(tint: tint) { content }
                .environment(\.topicTint, tint)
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
