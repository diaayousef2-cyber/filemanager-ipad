import SwiftUI
import FileManagerCore

/// A page of the browser's settings: its color, its badge, and what is chosen on it in a word.
enum BrowserSettingsPage: String, CaseIterable, Identifiable {
    case search, layout, websites, shields, popups, privacy, downloads
    var id: Self { self }
    var title: String {
        switch self {
        case .search: "Start and Search"
        case .layout: "Layout and Gestures"
        case .websites: "Websites"
        case .shields: "Shields"
        case .popups: "Pop-ups"
        case .privacy: "Privacy"
        case .downloads: "Downloads"
        }
    }
    var symbol: String {
        switch self {
        case .search: "magnifyingglass"
        case .layout: "hand.draw.fill"
        case .websites: "globe"
        case .shields: "shield.lefthalf.filled"
        case .popups: "macwindow.badge.plus"
        case .privacy: "hand.raised.fill"
        case .downloads: "arrow.down.circle.fill"
        }
    }
    var tint: Color {
        switch self {
        case .search: Design.Topic.text.color
        case .layout: Design.Topic.text.color
        case .websites: Design.Topic.web.color
        case .shields: Design.Topic.downloads.color
        case .popups: Design.Topic.archives.color
        case .privacy: Design.Topic.music.color
        case .downloads: Design.Topic.downloads.color
        }
    }
}

struct BrowserSettingsPanel: View {
    @ObservedObject var model: BrowserModel
    var close: () -> Void
    @Namespace private var space

    var body: some View {
        PanelSheet("Browser Settings", size: .large, onClose: close) {
            ScrollView {
                VStack(spacing: Design.Space.m) {
                    if let error = model.error { NoticeBanner(error, symbol: "exclamationmark.circle", tone: .warning) { model.error = nil }.accessibilityIdentifier("browser.panelError") }
                    if let memory = model.recoveryMemory, let owner = model.recoveryOwner, let vault = model.vault {
                        BrowserRecoveryCard(memory: memory, model: model, owner: owner, vault: vault)
                    }
                    FilledGrid(minimum: 210) {
                        ForEach(Array(pages.enumerated()), id: \.element) { index, page in tile(page).entrance(index) }
                    }
                }
                .padding(Design.Space.l)
            }
            .pageBackground(model.tint)
        }
    }

    private var pages: [BrowserSettingsPage] { BrowserSettingsPage.allCases.filter { $0 != .downloads || model.downloads != nil } }

    private func tile(_ page: BrowserSettingsPage) -> some View {
        NavigationLink { BrowserSettingsPageView(model: model, page: page).zooms(from: page, in: space) } label: {
            TopicTile(title: page.title, symbol: page.symbol, tint: page.tint, fact: fact(page), detail: detail(page))
        }
        .buttonStyle(.pressCard).hovers(.lift, radius: Design.Radius.card)
        .zoomSource(page, in: space, radius: Design.Radius.card)
        .accessibilityIdentifier(page == .downloads ? "browser.downloadSettings" : "browser.settings." + page.rawValue)
    }
    private func fact(_ page: BrowserSettingsPage) -> String? {
        switch page {
        case .search: model.preferences.searchEngine.rawValue
        case .layout: nil
        case .websites: model.siteSettings.isEmpty ? nil : Format.count(model.siteSettings.count, "website")
        case .shields: model.shieldTotal > 0 ? model.shieldTotal.formatted(.number.notation(.compactName)) + " blocked" : "On"
        case .popups: { let count = model.preferences.shield.popupRules.rules.count; return count > 0 ? Format.count(count, "rule") : nil }()
        case .privacy: nil
        case .downloads: model.downloads?.badged(privately: model.privateLibrary) == true ? "Busy" : nil
        }
    }
    private func detail(_ page: BrowserSettingsPage) -> String {
        switch page {
        case .search: "Homepage, search engine, shortcuts"
        case .layout: "Bars, swipes, next page"
        case .websites: "Version, appearance, HTTPS"
        case .shields: "Ads, trackers, filter lists"
        case .popups: "Rules for windows"
        case .privacy: "History, clear browsing data"
        case .downloads: "Folder, quality, speed"
        }
    }
}

/// The frame of a page of these settings.
struct BrowserSettingsForm<Content: View>: View {
    private let title: String
    private let tint: Color
    private let content: Content
    init(_ title: String, tint: Color, @ViewBuilder content: () -> Content) { self.title = title; self.tint = tint; self.content = content() }
    var body: some View {
        CardForm(tint: tint) { content }
            .environment(\.topicTint, tint)
            .readableColumn()
            .appNavigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
    }
}

extension BrowserModel {
    static let cookieListID = "easylist-cookie"
    var cookieBannersHidden: Bool {
        shield.lists(preferences.shield).first { $0.id == Self.cookieListID }.map { preferences.shield.isEnabled($0) } ?? false
    }
    func setCookieBannersHidden(_ value: Bool) { setFilterList(Self.cookieListID, enabled: value) }

    func preference<Value: Equatable>(_ key: WritableKeyPath<BrowserPreferences, Value>) -> Binding<Value> {
        Binding(get: { self.preferences[keyPath: key] }, set: { self.changePreference(key, to: $0) })
    }
}

/// One of a few named choices, with its badge.
struct ChoicePicker<Value: Hashable & CaseIterable & RawRepresentable>: View where Value.AllCases: RandomAccessCollection, Value.RawValue == String {
    let title: String
    let symbol: String
    @Binding var selection: Value
    let names: KeyPath<Value, String>
    init(_ title: String, symbol: String, selection: Binding<Value>, names: KeyPath<Value, String> = \.rawValue) {
        self.title = title; self.symbol = symbol; _selection = selection; self.names = names
    }
    var body: some View {
        Picker(selection: $selection) { ForEach(Value.allCases, id: \.self) { Text($0[keyPath: names]).tag($0) } } label: { RowLabel(title, symbol: symbol) }
    }
}

private struct BrowserSettingsPageView: View {
    @ObservedObject var model: BrowserModel
    let page: BrowserSettingsPage
    @State private var clearing = false

    var body: some View {
        switch page {
        case .search: BrowserSearchSettings(model: model)
        case .layout: layout
        case .websites: websites
        case .shields: ShieldSettingsPage(model: model, shield: model.shield)
        case .popups:
            BrowserSettingsForm(page.title, tint: page.tint) {
                Section {
                    NavigationLink { PopupManager(model: model) } label: { RowLabel("Pop-up Manager", detail: "Rules for the open website", symbol: "macwindow.badge.plus") }
                    NavigationLink { PopupManager(model: model, globalOnly: true) } label: { RowLabel("Global Pop-up Rules", detail: "Rules for every website", symbol: "globe") }
                }
            }
        case .privacy:
            BrowserSettingsForm(page.title, tint: page.tint) {
                BrowserPanelError(model: model)
                Section {
                    ChoicePicker("Keep History", symbol: "clock.fill", selection: model.preference(\.historyRetention), names: \.title)
                    Button { clearing = true } label: { RowLabel("Clear Browsing Data…", symbol: "trash", destructive: true) }.accessibilityIdentifier("browser.clearData")
                }
            }
            .sheet(isPresented: $clearing) { BrowsingDataView(model: model) { clearing = false } }
        case .downloads: if let center = model.downloads { DownloadSettingsView(center: center) }
        }
    }

    private var layout: some View {
        BrowserSettingsForm(page.title, tint: page.tint) {
            Section {
                SettingToggle("Shrink Bars While Scrolling", symbol: "rectangle.topthird.inset.filled", isOn: model.preference(\.collapseBars)).accessibilityIdentifier("browser.collapseBars")
            } header: { Text("Layout") } footer: { Text("A quick swipe down, or the top of the page, brings the bars back. Swipe the address sideways to change tabs, or up for the tab overview. Hold the plus button for all tabs and groups, or a tab for its actions.") }
            Section {
                ChoicePicker("Load Next Page", symbol: "arrow.down.to.line", selection: model.preference(\.paging)).accessibilityIdentifier("browser.paging")
                SettingToggle("Pull Down to Refresh", symbol: "arrow.clockwise", isOn: model.preference(\.pullToRefresh)).accessibilityIdentifier("browser.pullToRefresh")
                ChoicePicker("Swipe Between Pages", symbol: "arrow.left.arrow.right", selection: model.preference(\.swipeNavigation), names: \.title).accessibilityIdentifier("browser.swipeArea")
            } header: { Text("Scrolling and Gestures") } footer: {
                Text("Lists split into pages (search results, forums, shops) can continue below while you scroll. With the overlay button, a round button offers it near the end of such a page: tap it for this page, or hold it to always or never do it on that website. A website can have its own choice in Site Controls (the shield beside the address).")
            }
        }
    }

    private var websites: some View {
        BrowserSettingsForm(page.title, tint: page.tint) {
            Section {
                NavigationLink { WebsiteSettingsList(model: model) } label: { RowLabel("Website Settings", detail: "Websites with choices of their own", symbol: "slider.horizontal.3", value: model.siteSettings.count.formatted()) }
                    .accessibilityIdentifier("browser.websiteSettings")
            }
            Section("How Pages Look") {
                ChoicePicker("Website Version", symbol: "desktopcomputer", selection: model.preference(\.websiteMode)).accessibilityIdentifier("browser.defaultWebsiteMode")
                ChoicePicker("Website Appearance", symbol: "circle.lefthalf.filled", selection: model.preference(\.appearance))
                SettingToggle("Hide Cookie Banners", symbol: "birthday.cake.fill", isOn: Binding(get: { model.cookieBannersHidden }, set: { model.setCookieBannersHidden($0) }))
                BrowserAgentField(defaultName: nil, choice: model.preferences.agent, custom: model.preferences.customAgent,
                                  choose: { model.changePreference(\.agent, to: $0 ?? .automatic) },
                                  useCustom: { text in model.changePreference(\.customAgent, to: text); model.changePreference(\.agent, to: .custom) })
            }
            Section {
                ChoicePicker("HTTPS", symbol: "lock.fill", selection: model.preference(\.https), names: \.title).accessibilityIdentifier("browser.https")
                SettingToggle("Remove Tracking from Links", symbol: "scissors", isOn: model.preference(\.stripTracking)).accessibilityIdentifier("browser.stripTracking")
            } header: { Text("Connections and Links") } footer: {
                Text("HTTPS: plain-HTTP sites are tried securely first. An address typed without http:// or https:// falls back to plain HTTP when nothing answers securely, but never past a bad certificate. “HTTPS Only” never falls back, and warns before loading a site that has no secure version. Tracking: parts of a link that only follow you from site to site are left out.")
            }
            Section {
                SettingToggle("Offer Passkey Sign-in", symbol: "person.badge.key.fill", isOn: model.preference(\.passkeys)).accessibilityIdentifier("browser.passkeys")
            } footer: {
                Text("Passkeys saved on this iPad can’t be used here: iPadOS keeps them for Safari and browsers Apple approves. With passkey sign-in off, websites are told this browser has none, so Google and others ask for your password instead of a phone over Bluetooth.")
            }
        }
    }
}

/// Homepage, search engine, suggestions and search shortcuts.
private struct BrowserSearchSettings: View {
    @ObservedObject var model: BrowserModel
    @State private var home = ""
    @State private var homeError = false
    @State private var refused = 0

    var body: some View {
        BrowserSettingsForm(BrowserSettingsPage.search.title, tint: BrowserSettingsPage.search.tint) {
            BrowserPanelError(model: model)
            Section("Search") {
                ChoicePicker("Search Engine", symbol: "magnifyingglass", selection: model.preference(\.searchEngine)).accessibilityIdentifier("browser.searchEngine")
                NavigationLink { SearchShortcutsView(model: model) } label: { RowLabel("Search Shortcuts", symbol: "bolt.fill", value: model.preferences.shortcuts.count.formatted()) }
                    .accessibilityIdentifier("browser.shortcuts")
                SettingToggle("Suggestions While Typing", symbol: "text.magnifyingglass", isOn: model.preference(\.suggestions))
            }
            Section {
                HStack(spacing: Design.Space.m) {
                    SymbolTile(symbol: "house.fill", tint: BrowserSettingsPage.search.tint)
                    TextField("Homepage URL", text: $home)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled().submitLabel(.done)
                        .onSubmit(saveHome).frame(minHeight: Design.Size.touch).accessibilityIdentifier("browser.homepage")
                }
                .shake(refused)
                if homeError { Label("Enter a valid HTTP or HTTPS address.", systemImage: "exclamationmark.circle").font(.footnote).foregroundStyle(Design.danger) }
                HStack(spacing: Design.Space.s) {
                    Button(home.isEmpty ? "Use the Start Page" : "Save Homepage", action: saveHome).rowAction(prominent: true).accessibilityIdentifier("browser.saveHomepage")
                    if !model.incognito, let current = model.currentPageURL {
                        Button("Use Current Page") { home = current.absoluteString; saveHome() }.rowAction()
                    }
                }
                SettingToggle("Open Homepage in New Tabs", symbol: "plus.square.fill", isOn: model.preference(\.openHomepageInNewTabs)).disabled(model.preferences.homepage == nil)
            } header: { Text("Homepage") }
        }
        .motion(Design.Motion.quick, value: homeError)
        .onAppear { home = model.preferences.homepage?.absoluteString ?? "" }
    }

    private func saveHome() {
        let trimmed = home.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = BrowserPreferences.address(trimmed)
        homeError = !trimmed.isEmpty && url == nil
        guard !homeError else { refused += 1; Haptics.failure(); return }
        model.changePreference(\.homepage, to: url)
        home = url?.absoluteString ?? ""
        Haptics.success()
    }
}

/// `yt cats` style shortcuts: add, edit, remove, reorder.
struct SearchShortcutsView: View {
    @ObservedObject var model: BrowserModel
    @State private var keyword = ""
    @State private var name = ""
    @State private var template = ""
    @State private var question: Confirmation?

    var body: some View {
        CardForm(tint: BrowserSettingsPage.search.tint) {
            Section {
                ForEach(model.preferences.shortcuts) { item in
                    HStack(spacing: Design.Space.m) {
                        FactChip(item.keyword, tint: BrowserSettingsPage.search.tint)
                        VStack(alignment: .leading, spacing: Design.Space.xxs) {
                            Text(item.name)
                            Text(item.template).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                    }
                    .frame(minHeight: Design.Size.touch)
                    .accessibilityElement(children: .combine)
                }
                .onDelete { offsets in
                    var list = model.preferences.shortcuts
                    list.remove(atOffsets: offsets)
                    model.changePreference(\.shortcuts, to: list)
                }
                .onMove { offsets, destination in
                    var list = model.preferences.shortcuts
                    list.move(fromOffsets: offsets, toOffset: destination)
                    model.changePreference(\.shortcuts, to: list)
                }
            } footer: { Text("Type a keyword, a space and your search in the address bar: “yt cats” searches YouTube.") }
            Section("Add a Shortcut") {
                TextField("Keyword (letters and digits)", text: $keyword).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityIdentifier("shortcut.keyword")
                TextField("Name", text: $name).accessibilityIdentifier("shortcut.name")
                TextField("Address with %s for the search", text: $template).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityIdentifier("shortcut.template")
                Button(action: add) { RowLabel("Add Shortcut", symbol: "plus") }.disabled(!draft.isValid || model.preferences.shortcuts.contains { $0.keyword == draft.keyword })
                Button {
                    let restore = { model.changePreference(\.shortcuts, to: SearchShortcut.defaults) }
                    // Own ones would be gone for good.
                    if model.preferences.shortcuts.allSatisfy(SearchShortcut.defaults.contains) { restore() }
                    else { question = Confirmation("Restore the default shortcuts?", message: "Shortcuts you added or changed are deleted.", action: "Restore Defaults", run: restore) }
                } label: { RowLabel("Restore Default Shortcuts", symbol: "arrow.counterclockwise") }
            }
        }
        .environment(\.topicTint, BrowserSettingsPage.search.tint)
        .motion(value: model.preferences.shortcuts.map(\.id))
        .confirmation($question)
        .appNavigationTitle("Search Shortcuts") { ToolbarItem(placement: .topBarTrailing) { EditButton() } }
        .navigationBarTitleDisplayMode(.inline)
    }

    private var draft: SearchShortcut {
        SearchShortcut(keyword: keyword.trimmingCharacters(in: .whitespaces).lowercased(), name: name.trimmingCharacters(in: .whitespaces),
                       template: template.trimmingCharacters(in: .whitespaces))
    }

    private func add() {
        let item = draft
        guard item.isValid, model.preferences.shortcuts.count < SearchShortcut.maximum else { return }
        model.changePreference(\.shortcuts, to: SearchShortcut.sanitized(model.preferences.shortcuts + [item]))
        keyword = ""; name = ""; template = ""
        Haptics.success()
    }
}
