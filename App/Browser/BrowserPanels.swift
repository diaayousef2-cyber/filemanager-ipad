import SwiftUI
import FileManagerCore

/// A new tab: search, favorites as large tiles, recently closed tabs and recent pages.
struct BrowserStartPage: View {
    @ObservedObject var model: BrowserModel
    let tab: UUID
    var focusAddress: () -> Void
    var present: (BrowserPanel) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                VStack(alignment: .leading, spacing: 12) {
                    Text(model.incognito ? "Incognito" : "New Tab")
                        .font(.system(.largeTitle, design: .rounded, weight: .bold))
                    if model.incognito {
                        Text("Tabs, history and site data are forgotten when you end Incognito. Files you save stay in Downloads.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    Button(action: focusAddress) {
                        HStack(spacing: 10) {
                            Image(systemName: "magnifyingglass").foregroundStyle(Design.accent)
                            Text("Search with \(model.preferences.searchEngine.rawValue) or enter an address").font(.body.weight(.medium)).lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 16).frame(minHeight: 54)
                        .background(Design.panel, in: RoundedRectangle(cornerRadius: Design.Radius.tile))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.pressCard)
                    .accessibilityIdentifier("browser.startSearch")
                    if !model.preferences.shortcuts.isEmpty {
                        Text("Shortcuts: " + model.preferences.shortcuts.prefix(5).map { "\($0.keyword) → \($0.name)" }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }

                if !model.incognito, !model.bookmarks.favorites.isEmpty {
                    section("Favorites") {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 92, maximum: 120), spacing: 14)], spacing: 16) {
                            ForEach(model.bookmarks.favorites) { item in
                                if let address = item.address, let url = URL(string: address) { tile(item, url: url) }
                            }
                        }
                    }
                }

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 10)], spacing: 10) {
                    shortcut("Bookmarks", symbol: "book") { present(.bookmarks) }
                    if !model.incognito { shortcut("History", symbol: "clock") { present(.history) } }
                    shortcut("Downloads", symbol: "arrow.down.circle") { present(.downloads) }
                }

                if !model.recentlyClosedTabs.isEmpty {
                    section("Recently Closed") {
                        ForEach(model.recentlyClosedTabs.prefix(4)) { closed in
                            row(closed.tab.title, address: closed.tab.address, symbol: "arrow.uturn.backward") { model.reopen(closed) }
                        }
                    }
                }
                if !model.incognito {
                    let recent = Array(model.sessionEntries.prefix(5))
                    if !recent.isEmpty {
                        section("Recently Visited") {
                            ForEach(recent) { entry in
                                row(entry.title, address: entry.address, symbol: "arrow.up.right") {
                                    if let url = URL(string: entry.address) { model.loadPage(url, in: tab) }
                                }
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: 680, alignment: .leading)
            .padding(24).frame(maxWidth: .infinity, alignment: .top)
        }
        .background {
            LinearGradient(colors: [Design.accent.opacity(model.incognito ? 0.18 : 0.08), Design.canvas], startPoint: .topLeading, endPoint: .center)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("browser.startPage")
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline)
            content()
        }
    }

    private func tile(_ item: BrowserBookmark, url: URL) -> some View {
        Button { model.loadPage(url, in: tab) } label: {
            VStack(spacing: 8) {
                SiteIcon(icons: model.icons, address: url.absoluteString, title: item.title, size: 52)
                    .frame(width: 72, height: 72)
                    .background(Design.panel, in: RoundedRectangle(cornerRadius: 18))
                Text(item.title).font(.caption.weight(.medium)).lineLimit(2).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, minHeight: 112, alignment: .top)
            .contentShape(Rectangle())
            .hoverEffect(.lift)
        }
        .buttonStyle(.pressCard)
        .contextMenu {
            Button("Open in New Tab", systemImage: "plus.square") { model.openInNewTab(url, background: false) }
            Button("Copy Link", systemImage: "link") { UIPasteboard.general.url = url }
            Button("Remove Favorite", systemImage: "star.slash", role: .destructive) { model.deleteBookmark(item.id) }
        }
        .accessibilityLabel(item.title)
    }

    private func shortcut(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol).font(.subheadline.weight(.medium)).lineLimit(1)
                .padding(.horizontal, 14).frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                .background(Design.panel, in: RoundedRectangle(cornerRadius: Design.Radius.control)).contentShape(Rectangle())
        }.buttonStyle(.pressCard)
    }

    private func row(_ title: String, address: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                SiteIcon(icons: model.icons, address: address, title: title, size: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.subheadline.weight(.medium)).lineLimit(1)
                    Text(URL(string: address)?.host ?? address).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: symbol).font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14).frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
            .background(Design.panel, in: RoundedRectangle(cornerRadius: Design.Radius.control)).contentShape(Rectangle())
        }.buttonStyle(.pressCard)
    }
}

struct BrowserSessionsPanel: View {
    @ObservedObject var model: BrowserModel
    var close: () -> Void
    @State private var name = ""
    @State private var editing = false
    @State private var renaming: BrowserSession?
    @State private var removing: BrowserSession?
    @FocusState private var nameFocused: Bool

    var body: some View {
        NavigationStack {
            List {
                BrowserPanelError(model: model)
                Section {
                    ForEach(model.sessions.filter { $0.incognito != true }) { session in
                        sessionRow(session)
                            .contextMenu {
                                Button("Rename Session", systemImage: "pencil") { edit(session) }
                                Button("Delete Session", systemImage: "trash", role: .destructive) { removing = session }
                                    .disabled(model.sessions.filter { $0.incognito != true }.count < 2)
                            }
                    }
                    if editing {
                        TextField("Session name", text: $name).focused($nameFocused).submitLabel(.done).onSubmit(save)
                            .frame(minHeight: 44).accessibilityIdentifier("browser.sessionName")
                        HStack {
                            Button("Cancel") { editing = false }.buttonStyle(.borderless)
                            Spacer()
                            Button(renaming == nil ? "Create Session" : "Save Name", action: save).buttonStyle(.borderedProminent)
                                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }.frame(minHeight: 44)
                    } else {
                        Button { edit(nil) } label: { Label("New Session", systemImage: "plus").frame(minHeight: 44) }
                            .accessibilityIdentifier("browser.newSession")
                    }
                } header: { Text("Saved Sessions") } footer: {
                    Text("Each session keeps its own sign-ins, site storage, tabs, and history.")
                }
                Section {
                    if let session = model.sessions.first(where: { $0.incognito == true }) {
                        sessionRow(session)
                        Button("End Incognito", systemImage: "eye.slash", role: .destructive) { removing = session }
                            .frame(minHeight: 44)
                    } else {
                        Button { model.enterIncognito(); close() } label: { Label("Open Incognito", systemImage: "eye.slash").frame(minHeight: 44) }
                            .accessibilityIdentifier("browser.incognito.start")
                    }
                } footer: { Text("Incognito tabs and site data are temporary. Files you choose to save stay in Downloads.") }
            }
            .navigationTitle("Sessions")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done", action: close) } }
            .confirmationDialog(removing?.incognito == true ? "End Incognito?" : "Delete this session?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible, presenting: removing) { session in
                Button(session.incognito == true ? "End Incognito" : "Delete Session", role: .destructive) {
                    model.error = nil
                    model.deleteSession(session.id)
                    removing = nil
                }
            } message: { _ in Text("This clears the session’s tabs, history, sign-ins, and site data. Saved downloads stay in My Files.") }
        }
    }

    private func sessionRow(_ session: BrowserSession) -> some View {
        Button { model.switchSession(session.id); close() } label: {
            HStack(spacing: 12) {
                Image(systemName: session.incognito == true ? "eye.slash" : "person.crop.circle")
                    .font(.title3).foregroundStyle(Design.accent).frame(width: 32)
                VStack(alignment: .leading, spacing: 3) {
                    Text(session.name).font(.body.weight(.semibold))
                    Text("\(session.tabs.count) \(session.tabs.count == 1 ? "tab" : "tabs")").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if session.id == model.selectedSession { Image(systemName: "checkmark").foregroundStyle(Design.accent) }
            }.frame(minHeight: 48).contentShape(Rectangle())
        }.buttonStyle(.pressCard)
    }

    private func edit(_ session: BrowserSession?) {
        renaming = session
        name = session?.name ?? ""
        editing = true
        nameFocused = true
    }

    private func save() {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        model.error = nil
        if let renaming { model.renameSession(renaming.id, name: name) }
        else { model.newSession(name) }
        if model.error == nil { editing = false; nameFocused = false }
    }
}

struct BrowserSettingsPanel: View {
    @ObservedObject var model: BrowserModel
    var close: () -> Void
    @State private var home = ""
    @State private var homeError = false
    @State private var clearing = false

    var body: some View {
        NavigationStack {
            Form {
                BrowserPanelError(model: model)
                Section("Start and Search") {
                    Picker("Search engine", selection: preference(\.searchEngine)) {
                        ForEach(BrowserSearchEngine.allCases) { Text($0.rawValue).tag($0) }
                    }.accessibilityIdentifier("browser.searchEngine")
                    NavigationLink { SearchShortcutsView(model: model) } label: {
                        LabeledContent("Search Shortcuts", value: model.preferences.shortcuts.count.formatted())
                    }.frame(minHeight: 44).accessibilityIdentifier("browser.shortcuts")
                    Toggle("Suggestions while typing", isOn: preference(\.suggestions))
                    TextField("Homepage URL", text: $home)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled().submitLabel(.done)
                        .onSubmit(saveHome).frame(minHeight: 44).accessibilityIdentifier("browser.homepage")
                    if homeError { Label("Enter a valid HTTP or HTTPS address.", systemImage: "exclamationmark.circle").foregroundStyle(.red) }
                    Button(home.isEmpty ? "Use the Start Page" : "Save Homepage", action: saveHome).frame(minHeight: 44)
                        .accessibilityIdentifier("browser.saveHomepage")
                    if !model.incognito, let current = model.currentPageURL {
                        Button("Set Current Page as Homepage", systemImage: "house") { home = current.absoluteString; saveHome() }.frame(minHeight: 44)
                    }
                    Toggle("Open homepage in new tabs", isOn: preference(\.openHomepageInNewTabs)).disabled(model.preferences.homepage == nil)
                }
                Section {
                    Toggle("Shrink bars while scrolling", isOn: preference(\.collapseBars)).accessibilityIdentifier("browser.collapseBars")
                    Toggle("Show favorites bar", isOn: preference(\.favoritesBar))
                } header: { Text("Layout") } footer: { Text("Swipe the address sideways to change tabs, or up for the tab overview. Hold the plus button for all tabs and groups, or a tab for its actions.") }
                Section {
                    Picker("Load next page", selection: preference(\.paging)) {
                        ForEach(BrowserPagingMode.allCases) { Text($0.rawValue).tag($0) }
                    }.accessibilityIdentifier("browser.paging")
                    Toggle("Pull down to refresh", isOn: preference(\.pullToRefresh)).accessibilityIdentifier("browser.pullToRefresh")
                    Toggle("Offer passkey sign-in", isOn: preference(\.passkeys)).accessibilityIdentifier("browser.passkeys")
                    Picker("Swipe between pages", selection: preference(\.swipeNavigation)) {
                        ForEach(BrowserSwipeArea.allCases) { Text($0.rawValue).tag($0) }
                    }.accessibilityIdentifier("browser.swipeArea")
                } header: { Text("Scrolling and Gestures") } footer: {
                    Text("Lists split into pages (search results, forums, shops) can continue below while you scroll. With the overlay button, a round button offers it near the end of such a page: tap it for this page, or hold it to always or never do it on that website. A website can have its own choice in Site Controls (the shield beside the address). Passkeys saved on this iPad can’t be used here: iPadOS keeps them for Safari and browsers Apple approves. With passkey sign-in off, websites are told this browser has none, so Google and others ask for your password instead of a phone over Bluetooth.")
                }
                Section {
                    Picker("Website version", selection: preference(\.websiteMode)) {
                        ForEach(BrowserWebsiteMode.allCases) { Text($0.rawValue).tag($0) }
                    }.accessibilityIdentifier("browser.defaultWebsiteMode")
                    BrowserAgentField(defaultName: nil, choice: model.preferences.agent, custom: model.preferences.customAgent,
                                      choose: { model.changePreference(\.agent, to: $0 ?? .automatic) },
                                      useCustom: { text in model.changePreference(\.customAgent, to: text); model.changePreference(\.agent, to: .custom) })
                    Picker("Website appearance", selection: preference(\.appearance)) {
                        ForEach(BrowserAppearance.allCases) { Text($0.rawValue).tag($0) }
                    }
                    Picker("HTTPS", selection: preference(\.https)) {
                        ForEach(BrowserHTTPSMode.allCases) { Text($0.rawValue).tag($0) }
                    }.accessibilityIdentifier("browser.https")
                    Toggle("Hide cookie banners", isOn: Binding(get: { model.cookieBannersHidden }, set: { model.setCookieBannersHidden($0) }))
                    NavigationLink { WebsiteSettingsList(model: model) } label: {
                        LabeledContent("Website Settings", value: model.siteSettings.count.formatted())
                    }.frame(minHeight: 44).accessibilityIdentifier("browser.websiteSettings")
                } header: { Text("Websites") } footer: {
                    Text("HTTPS: plain-HTTP sites are tried securely first. “HTTPS only” warns before loading a site that has no secure version.")
                }
                ShieldSettingsSection(model: model, shield: model.shield)
                Section {
                    Picker("Keep history", selection: preference(\.historyRetention)) {
                        ForEach(BrowserHistoryRetention.allCases) { Text($0.rawValue).tag($0) }
                    }
                    Button("Clear Browsing Data…", systemImage: "trash", role: .destructive) { clearing = true }
                        .frame(minHeight: 44).accessibilityIdentifier("browser.clearData")
                } header: { Text("Privacy") }
                if let center = model.downloads {
                    Section("Downloads") {
                        NavigationLink { DownloadSettingsView(center: center) } label: {
                            Label("Download Settings", systemImage: "arrow.down.circle")
                        }.frame(minHeight: 44).accessibilityIdentifier("browser.downloadSettings")
                    }
                }
            }
            .navigationTitle("Browser Settings")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done", action: close) } }
            .onAppear { home = model.preferences.homepage?.absoluteString ?? "" }
            .sheet(isPresented: $clearing) { BrowsingDataView(model: model) { clearing = false } }
        }
    }

    private func preference<Value>(_ key: WritableKeyPath<BrowserPreferences, Value>) -> Binding<Value> {
        Binding(get: { model.preferences[keyPath: key] }, set: { model.changePreference(key, to: $0) })
    }

    private func saveHome() {
        let trimmed = home.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = BrowserPreferences.address(trimmed)
        homeError = !trimmed.isEmpty && url == nil
        guard !homeError else { return }
        model.changePreference(\.homepage, to: url)
        home = url?.absoluteString ?? ""
    }
}

/// `yt cats` style shortcuts: add, edit, remove, reorder.
struct SearchShortcutsView: View {
    @ObservedObject var model: BrowserModel
    @State private var keyword = ""
    @State private var name = ""
    @State private var template = ""

    var body: some View {
        Form {
            Section {
                ForEach(model.preferences.shortcuts) { item in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(item.keyword).font(.body.monospaced().weight(.semibold))
                            Text(item.name).foregroundStyle(.secondary)
                        }
                        Text(item.template).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .frame(minHeight: 44)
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
                Button("Add Shortcut", systemImage: "plus", action: add).disabled(!draft.isValid || model.preferences.shortcuts.contains { $0.keyword == draft.keyword })
                    .frame(minHeight: 44)
                Button("Restore Default Shortcuts") { model.changePreference(\.shortcuts, to: SearchShortcut.defaults) }.frame(minHeight: 44)
            }
        }
        .navigationTitle("Search Shortcuts")
        .toolbar { EditButton() }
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
    }
}
