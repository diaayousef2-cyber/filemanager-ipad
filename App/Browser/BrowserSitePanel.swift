import SwiftUI
import FileManagerCore

/// Shields and site controls for the focused page: shields, then the website's settings (or this tab's
/// overrides) and the website's permissions.
struct BrowserSitePanel: View {
    @ObservedObject var model: BrowserModel
    var close: () -> Void
    @State private var tabOnly = false

    var body: some View {
        PanelSheet("Site Controls", size: .popover, onClose: close) {
            CardForm(tint: model.currentShieldEffective.shields ? Design.Topic.calm.color : Design.Topic.calm.color) {
                BrowserPanelError(model: model)
                ShieldSiteSection(model: model, close: close)
                if let key = model.siteKey(for: model.controlPageURL) {
                    websiteSection(key)
                    permissionSection(key)
                } else {
                    EmptyState("No website is open", symbol: "globe", message: "Open a website to change its settings.", tint: Design.Topic.web.color)
                        .listRowBackground(Color.clear).listRowSeparator(.hidden)
                }
            }
            .environment(\.topicTint, Design.Topic.web.color)
        }
    }

    private func websiteSection(_ key: String) -> some View {
        let resolved = model.resolvedOptions
        let privately = model.incognito
        return Section {
            Picker("Apply to", selection: $tabOnly.animation(Design.Motion.resolved(Design.Motion.move))) {
                Text("Website").tag(false)
                Text("This Tab").tag(true)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("site.scope")
            Picker(selection: binding(\.websiteMode, site: \.websiteMode, key: key)) {
                Text("Default (\(model.preferences.websiteMode.rawValue))").tag(BrowserWebsiteMode?.none)
                ForEach(BrowserWebsiteMode.allCases) { Text($0.rawValue).tag(Optional($0)) }
            } label: { RowLabel("Website version", symbol: "desktopcomputer") }.accessibilityIdentifier("browser.tabWebsiteMode")
            Picker(selection: binding(\.appearance, site: \.appearance, key: key)) {
                Text("Default (\(model.preferences.appearance.rawValue))").tag(BrowserAppearance?.none)
                ForEach(BrowserAppearance.allCases) { Text($0.rawValue).tag(Optional($0)) }
            } label: { RowLabel("Appearance", symbol: "circle.lefthalf.filled") }.accessibilityIdentifier("browser.tabAppearance")
            if !tabOnly {
                let site = model.siteSettings(key, privately: privately)
                BrowserAgentField(defaultName: model.preferences.agent.rawValue, choice: site?.agent, custom: site?.customAgent ?? "",
                                  choose: { value in model.changeSite(key) { $0.agent = value; if value != .custom { $0.customAgent = nil } } },
                                  useCustom: { text in model.changeSite(key) { $0.agent = .custom; $0.customAgent = text } })
            }
            ZoomRow(zoom: resolved.zoom) { set(zoom: $0, key: key) }
            SettingToggle("Allow JavaScript", symbol: "curlybraces", isOn: Binding(get: { resolved.allowJavaScript }, set: { value in
                if tabOnly { model.setTabOption(\.allowJavaScript, to: value) }
                else { model.changeSite(key) { $0.allowJavaScript = value ? nil : false } }
            }))
            if !tabOnly {
                SiteBehaviorToggles(model: model, key: key, privately: privately)
                SettingToggle("Open articles in Reader", symbol: "doc.plaintext.fill", isOn: Binding(get: { model.siteSettings(key, privately: privately)?.reader == true },
                                                                                                   set: { value in model.changeSite(key) { $0.reader = value } }))
            }
            if tabOnly, model.activeTab.options != nil {
                Button { model.setTabOptions(nil) } label: { RowLabel("Use Website Settings for This Tab", symbol: "arrow.uturn.backward") }
            } else if !tabOnly, model.siteSettings(key, privately: privately).map({ !$0.isEmpty }) == true {
                Button(role: .destructive) { model.resetSite(key) } label: { RowLabel("Reset Website Settings", symbol: "arrow.counterclockwise", destructive: true) }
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
                PermissionRow(kind: kind, selection: Binding(get: { model.siteSettings(key, privately: privately)?[keyPath: kind.setting] ?? .ask },
                                                             set: { value in model.changeSite(key) { $0[keyPath: kind.setting] = value } }))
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

/// Smaller, the zoom itself, larger: the letter grows with it, and a tap on the number goes back to 100 %.
private struct ZoomRow: View {
    let zoom: Int
    let set: (Int) -> Void
    var body: some View {
        HStack(spacing: 0) {
            RowLabel("Page zoom", symbol: "textformat.size")
            Spacer(minLength: Design.Space.s)
            IconButton("Zoom out", symbol: "minus") { step(false) }.disabled(zoom <= BrowserZoom.range.lowerBound)
            Button { Haptics.select(); set(100) } label: {
                RollingText("\(zoom)%", value: Double(zoom)).font(Design.Typography.readout.weight(.semibold)).foregroundStyle(zoom == 100 ? Color.secondary : Design.accent)
                    .frame(minWidth: 52, minHeight: Design.Size.touch).contentShape(Rectangle())
            }
            .accessibilityLabel("Page zoom").accessibilityValue("\(zoom) percent").accessibilityHint("Sets it back to 100 percent")
            IconButton("Zoom in", symbol: "plus") { step(true) }.disabled(zoom >= BrowserZoom.range.upperBound)
        }
        .buttonStyle(.press)
    }
    private func step(_ larger: Bool) { Haptics.select(); set(BrowserZoom.step(zoom, larger: larger)) }
}

private struct PermissionRow: View {
    let kind: BrowserPermissionKind
    @Binding var selection: SitePermission
    var body: some View {
        Picker(selection: $selection) { ForEach(SitePermission.allCases) { Text($0.rawValue).tag($0) } } label: {
            RowLabel(kind.title, symbol: kind.symbol, tint: selection == .allow ? Design.success : selection == .deny ? Design.danger : Design.Topic.calm.color)
        }
        .motion(Design.Motion.quick, value: selection)
    }
}

/// A website's own choice for loading the next page and pulling to refresh. Saved only while it
/// differs from the browser's setting, so a website without one keeps following that setting.
private struct SiteBehaviorToggles: View {
    @ObservedObject var model: BrowserModel
    let key: String
    let privately: Bool

    var body: some View {
        Picker(selection: Binding(get: { model.siteSettings(key, privately: privately)?.paging },
                                  set: { value in model.changeSite(key, privately: privately) { $0.paging = value } })) {
            Text("Default (\(model.preferences.paging.rawValue))").tag(BrowserPagingMode?.none)
            ForEach(BrowserPagingMode.allCases) { Text($0.rawValue).tag(Optional($0)) }
        } label: { RowLabel("Load next page", symbol: "arrow.down.to.line") }.accessibilityIdentifier("site.paging")
        toggle("Pull down to refresh", "arrow.clockwise", \.pullToRefresh, standard: model.preferences.pullToRefresh).accessibilityIdentifier("site.pullToRefresh")
        toggle("Offer passkey sign-in", "person.badge.key.fill", \.passkeys, standard: model.preferences.passkeys).accessibilityIdentifier("site.passkeys")
    }

    private func toggle(_ title: String, _ symbol: String, _ path: WritableKeyPath<BrowserSiteSettings, Bool?>, standard: Bool) -> some View {
        SettingToggle(title, symbol: symbol, isOn: Binding(get: { model.siteSettings(key, privately: privately)?[keyPath: path] ?? standard },
                                                           set: { value in model.changeSite(key, privately: privately) { $0[keyPath: path] = value == standard ? nil : value } }))
    }
}

/// Every website with its own settings; swipe to reset.
struct WebsiteSettingsList: View {
    @ObservedObject var model: BrowserModel
    @State private var query = ""

    var body: some View {
        let keys = model.siteSettings.keys.filter { query.isEmpty || $0.localizedCaseInsensitiveContains(query) }.sorted()
        CardList(tint: Design.Topic.web.color) {
            ForEach(keys, id: \.self) { key in
                NavigationLink { WebsiteSettingsDetail(model: model, key: key) } label: {
                    SiteRow(icons: model.icons, address: "https://" + key, title: key, detail: Self.summary(model.siteSettings[key] ?? BrowserSiteSettings()))
                }
                .swipeActions { Button("Reset", systemImage: "arrow.counterclockwise", role: .destructive) { model.resetSite(key, privately: false) } }
            }
        }
        .motion(value: keys)
        .overlay {
            if model.siteSettings.isEmpty {
                EmptyState("No website settings", symbol: "globe", message: "Websites where you change the version, zoom, JavaScript or a permission appear here.", tint: Design.Topic.web.color)
            } else if keys.isEmpty { NoResults(query: query) }
        }
        .searchable(text: $query, prompt: "Find a website").searchBeforeDone()
        .appNavigationTitle("Website Settings")
        .navigationBarTitleDisplayMode(.inline)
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
        BrowserSettingsForm(key, tint: Design.Topic.web.color) {
            Section {
                Picker(selection: field(\.websiteMode)) {
                    Text("Default").tag(BrowserWebsiteMode?.none)
                    ForEach(BrowserWebsiteMode.allCases) { Text($0.rawValue).tag(Optional($0)) }
                } label: { RowLabel("Website version", symbol: "desktopcomputer") }
                Picker(selection: field(\.appearance)) {
                    Text("Default").tag(BrowserAppearance?.none)
                    ForEach(BrowserAppearance.allCases) { Text($0.rawValue).tag(Optional($0)) }
                } label: { RowLabel("Appearance", symbol: "circle.lefthalf.filled") }
                ZoomRow(zoom: model.siteSettings[key]?.zoom ?? 100) { value in model.changeSite(key, privately: false) { $0.zoom = value } }
                SettingToggle("Allow JavaScript", symbol: "curlybraces", isOn: Binding(get: { model.siteSettings[key]?.allowJavaScript ?? true },
                                                                                    set: { value in model.changeSite(key, privately: false) { $0.allowJavaScript = value ? nil : false } }))
                SiteBehaviorToggles(model: model, key: key, privately: false)
                SettingToggle("Open articles in Reader", symbol: "doc.plaintext.fill", isOn: Binding(get: { model.siteSettings[key]?.reader == true },
                                                                                                   set: { value in model.changeSite(key, privately: false) { $0.reader = value } }))
            }
            Section("Permissions") {
                ForEach(BrowserPermissionKind.allCases) { kind in
                    PermissionRow(kind: kind, selection: Binding(get: { model.siteSettings[key]?[keyPath: kind.setting] ?? .ask },
                                                                 set: { value in model.changeSite(key, privately: false) { $0[keyPath: kind.setting] = value } }))
                }
            }
            Section { Button(role: .destructive) { model.resetSite(key, privately: false) } label: { RowLabel("Reset Website", symbol: "arrow.counterclockwise", destructive: true) } }
        }
    }

    private func field<Value>(_ path: WritableKeyPath<BrowserSiteSettings, Value?>) -> Binding<Value?> {
        Binding(get: { model.siteSettings[key]?[keyPath: path] }, set: { value in model.changeSite(key, privately: false) { $0[keyPath: path] = value } })
    }
}
