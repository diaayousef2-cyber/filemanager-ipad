import SwiftUI
import FileManagerCore

/// The filter lists: how far they are, updating, switching and adding them.
struct ShieldListsView: View {
    @ObservedObject var model: BrowserModel
    @ObservedObject var shield: BrowserShield
    @State private var address = ""
    @State private var adding = false

    private static let categories: [(String, String)] = [
        ("ads", "Ads"), ("privacy", "Privacy"), ("security", "Security"), ("regional", "Regional"),
        ("annoyances", "Annoyances"), ("unbreak", "Fixes and Anti-Adblock"), ("custom", "Added by You")
    ]

    var body: some View {
        let settings = model.preferences.shield
        let lists = shield.lists(settings)
        BrowserSettingsForm("Filter Lists", tint: BrowserSettingsPage.shields.tint) {
            BrowserPanelError(model: model)
            Section {
                status
                Button {
                    Task { await model.updateFilterLists() }
                } label: {
                    HStack {
                        RowLabel("Update Now", symbol: "arrow.clockwise")
                        Spacer(minLength: 0)
                        if shield.updating { ProgressRing(size: 22) }
                    }
                }
                .disabled(shield.updating)
                .accessibilityIdentifier("shield.lists.update")
                SettingToggle("Update Weekly", symbol: "calendar", isOn: Binding(get: { settings.autoUpdate }, set: { value in model.changeShieldSettings { $0.autoUpdate = value } }))
            } footer: {
                Text((settings.lastUpdate.map { "Last updated " + $0.formatted(.relative(presentation: .named)) + ". " } ?? "Using the lists bundled with the app. ")
                     + "Updates download only the list files (and their sublists) while the browser is open.")
            }
            ForEach(Self.categories, id: \.0) { category, title in
                let group = lists.filter { $0.category == category }
                if !group.isEmpty {
                    Section(title) {
                        ForEach(group) { list in row(list, settings: settings) }
                    }
                }
            }
            Section {
                HStack {
                    TextField("https://example.com/filters.txt", text: $address)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .submitLabel(.done).onSubmit(add).frame(minHeight: 44)
                        .accessibilityIdentifier("shield.lists.address")
                    if adding { ProgressRing(size: 24) }
                    else {
                        Button("Add", action: add).rowAction(prominent: true).disabled(address.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            } header: { Text("Add a List") } footer: {
                Text("Adblock Plus, uBlock Origin and AdGuard lists work. Unsupported rules are skipped; lists never run their own code.")
            }
        }
        .motion(value: lists.map(\.id))
    }

    @ViewBuilder private var status: some View {
        switch shield.phase {
        case .compiling(let done, let total):
            let share = Double(done) / Double(max(1, total))
            HStack(spacing: Design.Space.l) {
                LiquidGauge(level: share, tint: BrowserSettingsPage.shields.tint) { Text(Format.percent(share)).font(.footnote.weight(.bold).monospacedDigit()).foregroundStyle(share > 0.5 ? Color.white : Color.primary) }
                    .frame(width: 58, height: 58)
                RollingText("Preparing list \(done + 1) of \(total)…", value: Double(done)).font(.subheadline)
            }
        case .loading: HStack(spacing: Design.Space.m) { ProgressRing(size: 24); Text("Loading filter lists…").font(.subheadline) }.frame(minHeight: Design.Size.touch)
        case .failed(let message): NoticeBanner(message, symbol: "exclamationmark.triangle.fill", tone: .warning)
        case .ready, .idle:
            if let statistics = shield.statistics { ShieldCounts(statistics: statistics) } else { Text("No lists are active.").foregroundStyle(.secondary) }
        }
    }

    private func row(_ list: ShieldListInfo, settings: ShieldSettings) -> some View {
        let state = settings.lists[list.id]
        return Toggle(isOn: Binding(get: { settings.isEnabled(list) }, set: { model.setFilterList(list.id, enabled: $0) })) {
            VStack(alignment: .leading, spacing: 3) {
                Text(list.title).font(.body.weight(.medium))
                Text(list.summary).font(.caption).foregroundStyle(.secondary)
                Text(version(list, state: state)).font(.caption2).foregroundStyle(.tertiary)
            }
        }
        .frame(minHeight: 52)
        .contextMenu {
            if list.custom {
                Button("Remove List", systemImage: "trash", role: .destructive) { model.removeFilterList(list.id) }
            } else if state?.sha256 != nil {
                Button("Use Bundled Version", systemImage: "arrow.uturn.backward") { model.resetFilterList(list.id) }
            }
            if let url = list.url { Button("Copy List Address", systemImage: "link") { UIPasteboard.general.url = url } }
        }
        .swipeActions {
            if list.custom { SwipeRemove("Remove", symbol: "trash") { model.removeFilterList(list.id) } }
        }
    }

    private func version(_ list: ShieldListInfo, state: ShieldListState?) -> String {
        let blocks = switch list.group { case .ads: "Blocks ads"; case .trackers: "Blocks trackers"; case .malware: "Blocks dangerous sites" }
        if shield.damaged.contains(list.id) {
            return blocks + (list.bundledFile == nil ? " · Paused: its copy is damaged" : " · Using the bundled copy: the downloaded one is damaged")
                + (list.url == nil ? "" : model.preferences.shield.autoUpdate ? ". It is loaded again by itself." : ". Update Now loads it again.")
        }
        if let updated = state?.updated, state?.sha256 != nil { return blocks + " · Updated " + updated.formatted(date: .abbreviated, time: .shortened) }
        return blocks + " · " + (list.custom ? "Added list" : "Bundled " + list.bundledVersion)
    }

    private func add() {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !adding else { return }
        adding = true
        Task {
            if await model.addFilterList(text) { address = "" }
            adding = false
        }
    }
}
