import SwiftUI
import FileManagerCore

/// Download settings: where files go, how fast, when, and how videos are saved. A page of Settings, a page of the
/// browser's settings, and a sheet of the downloads list (`titled` off).
struct DownloadSettingsView: View {
    let center: DownloadCenter
    var titled = true
    @EnvironmentObject private var app: AppModel
    @State private var choosing = false
    @State private var updating = false
    @State private var updateResult: String?
    private let keeper = BackgroundKeeper.shared

    var body: some View {
        Group { if titled { SettingsForm("Download Settings", page: .downloads) { sections } } else { CardForm { sections }.environment(\.topicTint, SettingsPage.downloads.tint) } }
            .motion(value: center.settings)
            .sheet(isPresented: $choosing) {
                DestinationPicker(request: DestinationRequest(items: [], mode: .choose) { target in
                    switch target {
                    case .publicFolder(let path): center.change { $0.publicFolder = path.isEmpty ? "Downloads" : path }
                    case .vaultFolder(let id): center.setVaultFolder(id)
                    }
                }, model: app)
            }
    }

    @ViewBuilder private var sections: some View {
        place
        removing
        speed
        schedule
        power
        videos
        detection
    }

    // MARK: Where

    private var place: some View {
        Section {
            Button { choosing = true } label: {
                RowLabel(app.inVault ? "Private Download Folder" : "Download Folder", symbol: app.inVault ? "lock.shield" : "folder", tint: Design.Topic.storage.color, value: folderName).contentShape(Rectangle())
            }
            .foregroundStyle(.primary).accessibilityIdentifier("downloads.folder").setting("downloads.folder")
            if app.inVault ? center.vaultFolder?.id != nil : center.settings.publicFolder != "Downloads" {
                Button("Use the Downloads Folder", systemImage: "arrow.uturn.backward") {
                    if app.inVault { center.setVaultFolder(nil) } else { center.change { $0.publicFolder = "Downloads" } }
                }
            }
            Toggle(isOn: binding(\.askBefore)) { RowLabel("Ask Before Downloading", detail: "Save, Save As or Cancel", symbol: "questionmark.circle", tint: Design.Topic.downloads.color) }
                .accessibilityIdentifier("downloads.ask").setting("downloads.ask")
            Toggle(isOn: binding(\.organizeByKind)) { RowLabel("Sort into Folders by Kind", symbol: "square.grid.3x3.square", tint: Design.Topic.documents.color) }
                .accessibilityIdentifier("downloads.organize").setting("downloads.organize")
            if !app.inVault {
                NavigationLink { DownloadRulesView(center: center) } label: {
                    RowLabel("Folders for Sites and Kinds", symbol: "arrow.triangle.branch", tint: Design.Topic.security.color, value: center.settings.rules.isEmpty ? "None" : center.settings.rules.count.formatted())
                }
                .accessibilityIdentifier("downloads.rules").setting("downloads.rules")
            }
        // Without a heading, like the first card of every settings page: a heading takes the room above it away.
        } footer: {
            Text(app.inVault ? "While the private library is open, everything you download is saved inside it, in this folder (made when needed)."
                 : "Sorting puts files into Videos, Music, Pictures, Documents, Compressed, Apps and General. A folder chosen for one download always comes first, then the folders for sites and kinds.")
        }
    }
    private var folderName: String {
        if app.inVault { return center.vaultFolder?.name ?? "Downloads" }
        return center.settings.publicFolder.split(separator: "/").joined(separator: " › ")
    }

    private var removing: some View {
        Section {
            Picker(selection: binding(\.whenRemoving)) { ForEach(DownloadRemoval.allCases) { Text($0.title).tag($0) } } label: { RowLabel("When Removing a Download", symbol: "trash") }
                .pickerStyle(.menu).accessibilityIdentifier("downloads.removing").setting("downloads.removing")
        } footer: { Text("Whether the saved file goes to Recently Deleted when its download leaves the list. A file is only deleted when it is surely the one that was downloaded.") }
    }

    // MARK: Speed and time

    private var speed: some View {
        Section {
            Stepper(value: binding(\.activeDownloads), in: 1...10) { HStack { RowLabel("Downloads at Once", symbol: "square.stack.3d.down.right.fill"); Spacer(); RollingText(center.settings.activeDownloads).foregroundStyle(.secondary) } }
                .accessibilityIdentifier("downloads.active").setting("downloads.active")
            Stepper(value: binding(\.connections), in: 1...32) { HStack { RowLabel("Connections for Each", symbol: "point.3.connected.trianglepath.dotted"); Spacer(); RollingText(center.settings.connections).foregroundStyle(.secondary) } }
                .accessibilityIdentifier("downloads.connections")
            SettingToggle("Limit the Speed", symbol: "tortoise.fill", isOn: binding(\.limited)).accessibilityIdentifier("downloads.limited").setting("downloads.limited")
            if center.settings.limited {
                ValueSlider("All Downloads Together", value: Binding(get: { log10(Double(center.settings.speedLimit)) }, set: { exponent in center.change { $0.speedLimit = Self.round(pow(10, exponent)) } }),
                            in: 4.7...8, typing: TypedValue(range: 0.05...100, get: { Double(center.settings.speedLimit) / 1_000_000 }, set: { megabytes in center.change { $0.speedLimit = Int64((megabytes * 1_000_000).rounded()) } }),
                            low: "tortoise", high: "hare", id: "downloads.speed", format: { _ in Format.rate(Double(center.settings.speedLimit)) })
            }
            SettingToggle("Try Again by Itself", symbol: "arrow.clockwise", isOn: binding(\.retries)).accessibilityIdentifier("downloads.retries")
            SettingToggle("Use Cellular Data", symbol: "antenna.radiowaves.left.and.right", isOn: binding(\.cellular)).accessibilityIdentifier("downloads.cellular").setting("downloads.cellular")
        } header: { Text("Speed and Network") } footer: {
            Text("The limit works at once on everything that runs. Servers that allow fewer connections get fewer. After an error a download tries again on its own for about a day, and right away when the network is back. With cellular data off it waits for Wi-Fi; hotspots count as cellular.")
        }
    }
    /// Two digits are enough for a limit.
    private static func round(_ value: Double) -> Int64 {
        let unit = pow(10, (log10(max(1, value))).rounded(.down) - 1)
        return Int64((value / unit).rounded() * unit)
    }

    private var schedule: some View {
        Section {
            SettingToggle("Only at Certain Hours", symbol: "calendar.badge.clock", isOn: binding(\.schedule.enabled)).accessibilityIdentifier("downloads.schedule").setting("downloads.schedule")
            if center.settings.schedule.enabled {
                DatePicker("From", selection: time(\.schedule.start), displayedComponents: .hourAndMinute)
                DatePicker("Until", selection: time(\.schedule.stop), displayedComponents: .hourAndMinute)
                DaysPicker(days: binding(\.schedule.days))
            }
        } header: { Text("Schedule") } footer: {
            Text(center.settings.schedule.enabled ? "Outside these hours downloads wait. Start Now on a download makes an exception. The app has to be open, or still at work in the background." : "For example at night, when the network is free.")
        }
    }
    private func time(_ key: WritableKeyPath<DownloadSettings, Int>) -> Binding<Date> {
        Binding(get: { Calendar.current.date(bySettingHour: center.settings[keyPath: key] / 60, minute: center.settings[keyPath: key] % 60, second: 0, of: Date()) ?? Date() },
                set: { date in
                    let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
                    center.change { $0[keyPath: key] = (parts.hour ?? 0) * 60 + (parts.minute ?? 0) }
                })
    }

    private var power: some View {
        Section {
            SettingToggle("Keep Working in the Background", symbol: "moon.zzz.fill", isOn: Binding(get: { keeper.enabled }, set: { keeper.enabled = $0 }))
                .accessibilityIdentifier("downloads.background").setting("downloads.background")
            SettingToggle("Keep the Screen On While Downloading", symbol: "sun.max.fill", isOn: binding(\.keepAwake)).accessibilityIdentifier("downloads.awake")
            SettingToggle("Notify When a Download Finishes", symbol: "bell.badge.fill", isOn: binding(\.notifyWhenDone)).accessibilityIdentifier("downloads.notify")
        } header: { Text("While You Do Something Else") } footer: {
            Text("With the app open, a finished download is shown at the bottom of the screen; away from it, as a notification. Downloads and long file jobs go on after you leave the app or turn the screen off, as long as iPadOS allows; Device Capabilities shows how it does here. Whatever is stopped continues where it was." + (app.inVault ? " Private downloads stop when the library locks, and never show their names." : ""))
        }
    }

    // MARK: Videos

    private var videos: some View {
        Section {
            Picker(selection: binding(\.quality)) { ForEach(BrowserDownloadQuality.allCases) { Text($0.title).tag($0) } } label: { RowLabel("Quality", symbol: "sparkles.tv") }
                .accessibilityIdentifier("downloads.quality").setting("downloads.quality")
            SettingToggle("Ask for the Quality Each Time", symbol: "questionmark.bubble.fill", isOn: binding(\.askQuality)).accessibilityIdentifier("downloads.askQuality")
            Picker(selection: binding(\.subtitles)) { ForEach(DownloadSettings.Subtitles.allCases) { Text($0.title).tag($0) } } label: { RowLabel("Subtitles", symbol: "captions.bubble.fill") }
            if center.settings.subtitles != .none {
                Picker(selection: binding(\.subtitlePlace)) { ForEach(DownloadSettings.SubtitlePlace.allCases) { Text($0.title).tag($0) } } label: { RowLabel("Put Subtitles", symbol: "text.below.photo") }
            }
            SettingToggle("Title and Picture in the File", symbol: "photo.badge.checkmark", isOn: binding(\.artwork))
        } header: { Text("Videos and Streams") } footer: {
            Text("Compatible tracks save as one MP4. If they can’t be joined, their original files are kept. Turn off Ask About Quality to use your chosen quality.")
        }
    }

    private var detection: some View {
        Section {
            Button(action: update) {
                HStack {
                    RowLabel("Update yt-dlp and gallery-dl", symbol: "arrow.triangle.2.circlepath", tint: Design.Topic.downloads.color)
                    if updating { Spacer(); ProgressRing(size: 22) }
                }.contentShape(Rectangle())
            }
            .foregroundStyle(.primary).disabled(updating).accessibilityIdentifier("downloads.updateDetection").setting("downloads.updateDetection")
            if let updateResult { Text(updateResult).font(.subheadline).foregroundStyle(.secondary) }
        } header: { Text("Advanced Detection") } footer: {
            Text("Finds videos the page does not show openly, when you ask for it in Detected Media. Update it when a site stops working.")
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

    private func binding<Value>(_ key: WritableKeyPath<DownloadSettings, Value>) -> Binding<Value> {
        Binding(get: { center.settings[keyPath: key] }, set: { value in center.change { $0[keyPath: key] = value } })
    }
}

/// The days of the week as seven round switches, beginning with the region's first.
private struct DaysPicker: View {
    @Binding var days: Set<Int>
    var body: some View {
        let calendar = Calendar.current, order = (0..<7).map { (calendar.firstWeekday - 1 + $0) % 7 + 1 }
        HStack(spacing: Design.Space.xs) {
            ForEach(order, id: \.self) { day in
                let on = days.contains(day)
                Button {
                    Haptics.select()
                    // One day stays: a schedule without days would never let anything run.
                    if on { if days.count > 1 { days.remove(day) } } else { days.insert(day) }
                } label: {
                    Text(calendar.veryShortStandaloneWeekdaySymbols[day - 1]).font(.subheadline.weight(.semibold))
                        .foregroundStyle(on ? Design.onAccent : Color.primary).frame(maxWidth: .infinity, minHeight: 36)
                        .background(on ? Design.accent : Design.fill, in: Capsule()).frame(minHeight: Design.Size.touch).contentShape(Rectangle())
                }
                .buttonStyle(.press).accessibilityLabel(calendar.standaloneWeekdaySymbols[day - 1]).accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .motion(Design.Motion.quick, value: days)
    }
}

/// Folders for files of certain sites or kinds.
struct DownloadRulesView: View {
    let center: DownloadCenter
    @State private var editing: DownloadRule?
    var body: some View {
        CardList {
            if center.settings.rules.isEmpty {
                EmptyState("No Folders Set", symbol: "arrow.triangle.branch", message: "Send files of a site, or of some kinds, into a folder of their own.") {
                    Button("Add a Folder", systemImage: "plus") { editing = DownloadRule() }.primaryAction()
                }.listRowBackground(Color.clear)
            } else {
                Section {
                    ForEach(center.settings.rules) { rule in
                        Button { editing = rule } label: { RowLabel(Self.title(rule), detail: rule.folder.split(separator: "/").joined(separator: " › "), symbol: "folder", tint: Design.Topic.storage.color, filled: false).contentShape(Rectangle()) }
                            .foregroundStyle(.primary)
                            .swipeActions { SwipeRemove("Delete", symbol: "trash") { center.change { $0.rules.removeAll { $0.id == rule.id } } } }
                    }
                    .onMove { from, to in center.change { $0.rules.move(fromOffsets: from, toOffset: to) } }
                } footer: { Text("The first that fits counts. Touch and hold to change the order.") }
            }
        }
        .readableColumn()
        .appNavigationTitle("Folders for Sites") {
            ToolbarItem(placement: .topBarTrailing) { Button("Add", systemImage: "plus") { editing = DownloadRule() }.accessibilityIdentifier("downloads.rules.add") }
        }
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $editing) { rule in RuleEditor(rule: rule, center: center) }
    }
    static func title(_ rule: DownloadRule) -> String {
        let kinds = rule.extensions.map { "." + $0 }.joined(separator: ", ")
        if rule.site.isEmpty { return kinds }
        return rule.site + (kinds.isEmpty ? "" : ": " + kinds)
    }
}

private struct RuleEditor: View {
    let rule: DownloadRule
    let center: DownloadCenter
    @State private var site = ""
    @State private var kinds = ""
    @State private var folder = "Downloads"
    @State private var choosing = false
    @EnvironmentObject private var app: AppModel
    @Environment(\.dismiss) private var dismiss
    private var result: DownloadRule? { DownloadRule(id: rule.id, site: site, extensions: [kinds], folder: folder).sanitized }

    var body: some View {
        PanelSheet("Folder", size: .small, close: .cancel, confirm: PanelAction("Save", enabled: result != nil, id: "downloads.rules.save") {
            guard let result else { return }
            center.change { settings in
                if let index = settings.rules.firstIndex(where: { $0.id == result.id }) { settings.rules[index] = result } else { settings.rules.append(result) }
            }
            dismiss()
        }) {
            CardForm {
                Section {
                    TextField("Site, for example example.com", text: $site).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("Kinds, for example mp4, mkv", text: $kinds).textInputAutocapitalization(.never).autocorrectionDisabled()
                } footer: { Text("Fill in one or both. Without a site it counts for all of them.") }
                Section {
                    Button { choosing = true } label: { LabeledContent("Save To") { Text(folder.split(separator: "/").joined(separator: " › ")).foregroundStyle(.secondary) }.contentShape(Rectangle()) }.foregroundStyle(.primary)
                }
            }
        }
        .onAppear { site = rule.site; kinds = rule.extensions.joined(separator: ", "); folder = rule.folder }
        .sheet(isPresented: $choosing) {
            DestinationPicker(request: DestinationRequest(items: [], mode: .choose) { target in if case .publicFolder(let path) = target, !path.isEmpty { folder = path } }, model: app)
        }
    }
}
