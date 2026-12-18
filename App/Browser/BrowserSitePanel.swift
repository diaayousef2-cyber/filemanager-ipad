import SwiftUI
import FileManagerCore

/// Shields and site controls for the focused page: shields, then the website's settings (or this tab's
/// overrides) and the website's permissions.
struct BrowserSitePanel: View {
    @ObservedObject var model: BrowserModel
    var close: () -> Void
    @State private var tabOnly = false

    var body: some View {
        NavigationStack {
            Form {
                BrowserPanelError(model: model)
                ShieldSiteSection(model: model, close: close)
                if let key = model.siteKey(for: model.currentView.url ?? model.currentPageURL) {
                    websiteSection(key)
                    permissionSection(key)
                } else {
                    Section { Text("Open a website to change its settings.").foregroundStyle(.secondary) }
                }
            }
            .navigationTitle("Site Controls")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done", action: close) } }
        }
    }

    private func websiteSection(_ key: String) -> some View {
        let resolved = model.resolvedOptions
        let privately = model.incognito
        return Section {
            Picker("Apply to", selection: $tabOnly) {
                Text("Website").tag(false)
                Text("This Tab").tag(true)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("site.scope")
            Picker("Website version", selection: binding(\.websiteMode, site: \.websiteMode, key: key)) {
                Text("Default (\(model.preferences.websiteMode.rawValue))").tag(BrowserWebsiteMode?.none)
                ForEach(BrowserWebsiteMode.allCases) { Text($0.rawValue).tag(Optional($0)) }
            }.accessibilityIdentifier("browser.tabWebsiteMode")
            Picker("Appearance", selection: binding(\.appearance, site: \.appearance, key: key)) {
                Text("Default (\(model.preferences.appearance.rawValue))").tag(BrowserAppearance?.none)
                ForEach(BrowserAppearance.allCases) { Text($0.rawValue).tag(Optional($0)) }
            }.accessibilityIdentifier("browser.tabAppearance")
            if !tabOnly {
                let site = model.siteSettings(key, privately: privately)
                BrowserAgentField(defaultName: model.preferences.agent.rawValue, choice: site?.agent, custom: site?.customAgent ?? "",
                                  choose: { value in model.changeSite(key) { $0.agent = value; if value != .custom { $0.customAgent = nil } } },
                                  useCustom: { text in model.changeSite(key) { $0.agent = .custom; $0.customAgent = text } })
            }
            HStack {
                LabeledContent("Page zoom", value: "\(resolved.zoom)%")
                Spacer()
                Button { set(zoom: BrowserZoom.step(resolved.zoom, larger: false), key: key) } label: { Image(systemName: "minus").frame(width: 44, height: 36) }
                    .buttonStyle(.bordered).disabled(resolved.zoom <= BrowserZoom.range.lowerBound).accessibilityLabel("Zoom out")
                Button { set(zoom: BrowserZoom.step(resolved.zoom, larger: true), key: key) } label: { Image(systemName: "plus").frame(width: 44, height: 36) }
                    .buttonStyle(.bordered).disabled(resolved.zoom >= BrowserZoom.range.upperBound).accessibilityLabel("Zoom in")
            }
            Toggle("Allow JavaScript", isOn: Binding(get: { resolved.allowJavaScript }, set: { value in
                if tabOnly { model.setTabOption(\.allowJavaScript, to: value) }
                else { model.changeSite(key) { $0.allowJavaScript = value ? nil : false } }
            }))
            if !tabOnly {
                SiteBehaviorToggles(model: model, key: key, privately: privately)
                Toggle("Open articles in Reader", isOn: Binding(get: { model.siteSettings(key, privately: privately)?.reader == true },
                                                               set: { value in model.changeSite(key) { $0.reader = value } }))
            }
            if tabOnly, model.activeTab.options != nil {
                Button("Use Website Settings for This Tab") { model.setTabOptions(nil) }.frame(minHeight: 44)
            } else if !tabOnly, model.siteSettings(key, privately: privately).map({ !$0.isEmpty }) == true {
                Button("Reset Website Settings", role: .destructive) { model.resetSite(key) }.frame(minHeight: 44)
            }
            if !tabOnly { PageReportButton(model: model, tab: model.selectedTab) }
        } header: {
            Text(tabOnly ? "This Tab" : key).textCase(nil)
        } footer: {
            Text(tabOnly ? "Choices here apply to this tab only and beat the website’s settings."
                 : privately ? "Incognito: changes here last until the private session ends." : "Remembered for \(key) and its subdomains.")
        }
    }

    private func permissionSection(_ key: String) -> some View {
        let privately = model.incognito
        return Section {
            ForEach(BrowserPermissionKind.allCases) { kind in
                Picker(selection: Binding(get: { model.siteSettings(key, privately: privately)?[keyPath: kind.setting] ?? .ask },
                                          set: { value in model.changeSite(key) { $0[keyPath: kind.setting] = value } })) {
                    ForEach(SitePermission.allCases) { Text($0.rawValue).tag($0) }
                } label: { Label(kind.title, systemImage: kind.symbol) }
            }
        } header: { Text("Permissions") } footer: {
            Text("Websites ask before using these. Pop-ups are part of Shields above.")
        }
    }

    /// A tab-or-website binding for one option.
    private func binding<Value: Equatable>(_ tab: WritableKeyPath<BrowserTabOptions, Value?>, site: WritableKeyPath<BrowserSiteSettings, Value?>, key: String) -> Binding<Value?> {
        Binding(get: {
            tabOnly ? model.tabOptions[keyPath: tab] : model.siteSettings(key, privately: model.incognito)?[keyPath: site]
        }, set: { value in
            if tabOnly { model.setTabOption(tab, to: value) } else { model.changeSite(key) { $0[keyPath: site] = value } }
        })
    }

    private func set(zoom: Int, key: String) {
        if tabOnly { model.setTabOption(\.zoom, to: zoom) } else { model.changeSite(key) { $0.zoom = zoom } }
    }
}

/// A website's own choice for loading the next page and pulling to refresh. Saved only while it
/// differs from the browser's setting, so a website without one keeps following that setting.
private struct SiteBehaviorToggles: View {
    @ObservedObject var model: BrowserModel
    let key: String
    let privately: Bool

    var body: some View {
        Picker("Load next page", selection: Binding(get: { model.siteSettings(key, privately: privately)?.paging },
                                                    set: { value in model.changeSite(key, privately: privately) { $0.paging = value } })) {
            Text("Default (\(model.preferences.paging.rawValue))").tag(BrowserPagingMode?.none)
            ForEach(BrowserPagingMode.allCases) { Text($0.rawValue).tag(Optional($0)) }
        }.accessibilityIdentifier("site.paging")
        toggle("Pull down to refresh", \.pullToRefresh, standard: model.preferences.pullToRefresh).accessibilityIdentifier("site.pullToRefresh")
        toggle("Offer passkey sign-in", \.passkeys, standard: model.preferences.passkeys).accessibilityIdentifier("site.passkeys")
    }

    private func toggle(_ title: String, _ path: WritableKeyPath<BrowserSiteSettings, Bool?>, standard: Bool) -> some View {
        Toggle(title, isOn: Binding(get: { model.siteSettings(key, privately: privately)?[keyPath: path] ?? standard },
                                    set: { value in model.changeSite(key, privately: privately) { $0[keyPath: path] = value == standard ? nil : value } }))
    }
}

/// Every website with its own settings; swipe to reset.
struct WebsiteSettingsList: View {
    @ObservedObject var model: BrowserModel
    @State private var query = ""

    var body: some View {
        let keys = model.siteSettings.keys.filter { query.isEmpty || $0.localizedCaseInsensitiveContains(query) }.sorted()
        List {
            ForEach(keys, id: \.self) { key in
                NavigationLink { WebsiteSettingsDetail(model: model, key: key) } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(key).font(.body.weight(.medium))
                        Text(Self.summary(model.siteSettings[key] ?? BrowserSiteSettings())).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }.frame(minHeight: 44)
                }
                .swipeActions { Button("Reset", systemImage: "arrow.counterclockwise", role: .destructive) { model.resetSite(key, privately: false) } }
            }
        }
        .overlay {
            if model.siteSettings.isEmpty {
                ContentUnavailableView("No website settings", systemImage: "globe", description: Text("Websites where you change the version, zoom, JavaScript or a permission appear here."))
            }
        }
        .searchable(text: $query, prompt: "Find a website")
        .navigationTitle("Website Settings")
    }

    static func summary(_ settings: BrowserSiteSettings) -> String {
        var parts: [String] = []
        if let mode = settings.websiteMode { parts.append(mode.rawValue + " website") }
        if let appearance = settings.appearance { parts.append(appearance.rawValue) }
        if let zoom = settings.zoom { parts.append("\(zoom)%") }
        if settings.allowJavaScript == false { parts.append("JavaScript off") }
        for kind in BrowserPermissionKind.allCases {
            if let value = settings[keyPath: kind.setting] { parts.append(kind.title + " " + value.rawValue.lowercased()) }
        }
        if settings.reader == true { parts.append("Reader") }
        switch settings.paging {
        case .automatic: parts.append("Loads next page")
        case .overlay: parts.append("Next page with button")
        case .off: parts.append("No next page")
        case nil: break
        }
        if let refresh = settings.pullToRefresh { parts.append(refresh ? "Pull to refresh" : "No pull to refresh") }
        if let passkeys = settings.passkeys { parts.append(passkeys ? "Passkeys offered" : "No passkeys") }
        if let agent = settings.agent { parts.append("As " + (agent == .custom ? "custom browser" : agent.rawValue)) }
        return parts.joined(separator: " · ")
    }
}

/// One website's saved settings (always the saved ones, also while browsing privately).
private struct WebsiteSettingsDetail: View {
    @ObservedObject var model: BrowserModel
    let key: String

    var body: some View {
        Form {
            Section {
                Picker("Website version", selection: field(\.websiteMode)) {
                    Text("Default").tag(BrowserWebsiteMode?.none)
                    ForEach(BrowserWebsiteMode.allCases) { Text($0.rawValue).tag(Optional($0)) }
                }
                Picker("Appearance", selection: field(\.appearance)) {
                    Text("Default").tag(BrowserAppearance?.none)
                    ForEach(BrowserAppearance.allCases) { Text($0.rawValue).tag(Optional($0)) }
                }
                Picker("Page zoom", selection: Binding(get: { model.siteSettings[key]?.zoom ?? 100 }, set: { value in model.changeSite(key, privately: false) { $0.zoom = value } })) {
                    ForEach(BrowserZoom.levels, id: \.self) { Text("\($0)%").tag($0) }
                }
                Toggle("Allow JavaScript", isOn: Binding(get: { model.siteSettings[key]?.allowJavaScript ?? true },
                                                         set: { value in model.changeSite(key, privately: false) { $0.allowJavaScript = value ? nil : false } }))
                SiteBehaviorToggles(model: model, key: key, privately: false)
                Toggle("Open articles in Reader", isOn: Binding(get: { model.siteSettings[key]?.reader == true },
                                                                set: { value in model.changeSite(key, privately: false) { $0.reader = value } }))
            }
            Section("Permissions") {
                ForEach(BrowserPermissionKind.allCases) { kind in
                    Picker(selection: Binding(get: { model.siteSettings[key]?[keyPath: kind.setting] ?? .ask },
                                              set: { value in model.changeSite(key, privately: false) { $0[keyPath: kind.setting] = value } })) {
                        ForEach(SitePermission.allCases) { Text($0.rawValue).tag($0) }
                    } label: { Label(kind.title, systemImage: kind.symbol) }
                }
            }
            Section { Button("Reset Website", role: .destructive) { model.resetSite(key, privately: false) }.frame(minHeight: 44) }
        }
        .navigationTitle(key)
    }

    private func field<Value>(_ path: WritableKeyPath<BrowserSiteSettings, Value?>) -> Binding<Value?> {
        Binding(get: { model.siteSettings[key]?[keyPath: path] }, set: { value in model.changeSite(key, privately: false) { $0[keyPath: path] = value } })
    }
}
