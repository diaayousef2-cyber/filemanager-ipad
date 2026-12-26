import SwiftUI
import FileManagerCore

/// The shields of the browser: what they stopped, as a figure in a shield, and the pages behind them.
struct ShieldSettingsPage: View {
    @ObservedObject var model: BrowserModel
    @ObservedObject var shield: BrowserShield

    var body: some View {
        let settings = model.preferences.shield
        let on = ShieldEffectiveSettings.Switch.components.filter { $0 != .removeWall }
        let enabled = on.count { settings.defaults.value($0) ?? true }
        BrowserSettingsForm(BrowserSettingsPage.shields.title, tint: BrowserSettingsPage.shields.tint) {
            Section {
                VStack(spacing: Design.Space.s) {
                    ShieldFigure(up: true, count: model.shieldTotal)
                    Text("Blocked since install").font(.subheadline).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .ignore).accessibilityLabel("Blocked since install").accessibilityValue(model.shieldTotal.formatted())
            }
            .listRowBackground(Color.clear)
            Section {
                NavigationLink { ShieldDefaultsView(model: model) } label: { RowLabel("Shield Components", symbol: "shield.lefthalf.filled", value: "\(enabled) of \(on.count) on") }
                    .accessibilityIdentifier("shield.settings.components")
                NavigationLink { ShieldListsView(model: model, shield: shield) } label: { RowLabel("Filter Lists", symbol: "list.bullet.rectangle.fill", value: listSummary) }
                    .accessibilityIdentifier("browser.shieldLists")
                NavigationLink { ShieldMyFiltersView(model: model) } label: {
                    RowLabel("My Filters", symbol: "pencil.and.list.clipboard", value: settings.myFilters.isEmpty ? "None" : Format.count(settings.myFilters.split(separator: "\n").count, "line"))
                }
                .accessibilityIdentifier("shield.settings.myFilters")
                NavigationLink { ShieldSitesView(model: model) } label: { RowLabel("Site Settings", symbol: "globe", value: settings.scopes.count.formatted()) }
                    .accessibilityIdentifier("shield.settings.sites")
            } footer: {
                Text("Filter lists are compiled on this iPad; nothing about your browsing is sent anywhere.")
            }
        }
    }

    private var listSummary: String {
        switch shield.phase {
        case .compiling(let done, let total): return "Preparing \(done + 1) of \(total)…"
        case .loading: return "Loading…"
        case .failed: return "Needs attention"
        case .idle, .ready:
            return "\(shield.lists(model.preferences.shield).count { model.preferences.shield.isEnabled($0) }) on"
        }
    }
}

/// What a set of filters holds, as chips.
struct ShieldCounts: View {
    let statistics: ShieldStatistics
    var body: some View {
        FlowLayout(spacing: 6) {
            chip("network rules", statistics.networkRules + statistics.exceptionRules, "network", Design.Topic.web.color)
            chip("hiding rules", statistics.cosmeticSelectors, "eye.slash", Design.Topic.calm.color)
            chip("page fixes", statistics.scriptlets + statistics.procedural, "wrench.and.screwdriver", Design.Topic.tools.color)
            if statistics.unsupported > 0 { chip("skipped (unsupported)", statistics.unsupported, "exclamationmark.triangle", Design.warning) }
        }
        .padding(.vertical, Design.Space.xs)
    }
    private func chip(_ name: String, _ count: Int, _ symbol: String, _ tint: Color) -> some View { FactChip(count.formatted() + " " + name, symbol: symbol, tint: tint, value: Double(count)) }
}

/// The browser-wide value of every shield component and the anti-adblock behavior.
struct ShieldDefaultsView: View {
    @ObservedObject var model: BrowserModel

    var body: some View {
        let defaults = model.preferences.shield.defaults
        BrowserSettingsForm("Shield Components", tint: BrowserSettingsPage.shields.tint) {
            BrowserPanelError(model: model)
            Section {
                ForEach(ShieldEffectiveSettings.Switch.components, id: \.self) { field in
                    if field == .popups {
                        Picker(selection: Binding(get: { defaults.popups ?? .automatic }, set: { model.setDefaultPopups($0) })) {
                            Text("Smart").tag(ShieldSitePopups.automatic)
                            Text("Allow").tag(ShieldSitePopups.allow)
                            Text("Block All").tag(ShieldSitePopups.block)
                        } label: { RowLabel(field.title, detail: field.detail, symbol: field.symbol) }
                    } else {
                        Toggle(isOn: Binding(get: { defaults.value(field) ?? true }, set: { model.setShieldDefault(field, $0) })) { RowLabel(field.title, detail: field.detail, symbol: field.symbol) }
                            .accessibilityIdentifier("shield.default." + field.rawValue)
                    }
                }
            } header: { Text("Every Website") } footer: {
                Text("Websites, domains and pages can change any of these from the shield button in the address bar.")
            }
            Section {
                Picker(selection: Binding(get: { ShieldAntiAdblockMethod(ShieldEffectiveSettings.resolve([], defaults: defaults)) },
                                          set: { method in model.changeShieldSettings { method.apply(to: &$0.defaults) } })) {
                    ForEach(ShieldAntiAdblockMethod.allCases, id: \.self) { method in Text(method.title).tag(method) }
                } label: { RowLabel("Method", symbol: "theatermasks.fill") }
                SettingToggle("Watch for Ad-blocker Walls", symbol: "eye.trianglebadge.exclamationmark.fill", isOn: Binding(get: { model.preferences.shield.detectWalls }, set: { value in model.changeShieldSettings { $0.detectWalls = value } }))
                SettingToggle("Deal with Ad-blocker Walls by Itself", detail: "Takes walls away and uses the strongest ad-blocking method that works, without asking.", symbol: "wand.and.sparkles", isOn: Binding(get: { model.preferences.shield.autoEscalate }, set: { value in model.changeShieldSettings { $0.autoEscalate = value } }))
                    .accessibilityIdentifier("shield.settings.autoEscalate")
                    .disabled(!model.preferences.shield.detectWalls)
            } header: { Text("Anti-Adblock") } footer: {
                Text("Methods: " + ShieldAntiAdblockMethod.allCases.map { $0.title + " — " + $0.detail }.joined(separator: " ") + " When a page still asks you to disable the ad blocker, the shield takes the wall away or loads the page again with the next method, and remembers what worked on that website (Site Controls shows it, and can forget it). You are asked only when nothing worked.")
            }
        }
    }
}

/// The person's own filters in uBlock Origin / Adblock Plus syntax, checked before saving.
struct ShieldMyFiltersView: View {
    @ObservedObject var model: BrowserModel
    @State private var text = ""
    @State private var loaded = false
    @State private var check: ShieldStatistics?
    @FocusState private var focused: Bool

    var body: some View {
        BrowserSettingsForm("My Filters", tint: BrowserSettingsPage.shields.tint) {
            BrowserPanelError(model: model)
            Section {
                TextEditor(text: $text)
                    .font(.footnote.monospaced())
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .frame(minHeight: 280)
                    .focused($focused)
                    .accessibilityIdentifier("shield.myFilters.editor")
            } header: { Text("Filters") } footer: {
                Text("One filter per line: example.com##.banner, ||ads.example^, @@||cdn.example^$domain=site.com, example.com##+js(set, adsBlocked, false). Lines starting with ! are comments.")
            }
            if let check {
                Section("Check") {
                    ShieldCounts(statistics: check)
                }
            }
            if text.utf8.count > ShieldSettings.maximumMyFilters {
                Section { NoticeBanner("Filter text is too long", detail: "Shorten it to 256 KB before saving. Your existing filters are unchanged.", symbol: "text.badge.minus", tone: .warning) }
            }
            Section {
                Button { if model.setMyFilters(text) { focused = false; model.filtersDraft = nil; Haptics.success() } } label: { RowLabel("Save and Apply", symbol: "checkmark") }
                    .disabled(text == model.preferences.shield.myFilters || text.utf8.count > ShieldSettings.maximumMyFilters)
                    .accessibilityIdentifier("shield.myFilters.save")
                Button { text = model.preferences.shield.myFilters } label: { RowLabel("Revert", symbol: "arrow.uturn.backward", destructive: true) }
                    .disabled(text == model.preferences.shield.myFilters)
            } footer: {
                Text("Saving compiles your filters with the lists in the background; open pages pick them up when they reload.")
            }
        }
        .motion(value: check?.networkRules)
        .onAppear { if !loaded { text = model.filtersDraft ?? model.preferences.shield.myFilters; loaded = true } }
        .onChange(of: text) { _, now in model.filtersDraft = now == model.preferences.shield.myFilters ? nil : now }
        .task(id: text) {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            let snapshot = text
            guard !snapshot.isEmpty, snapshot.utf8.count <= ShieldSettings.maximumMyFilters else { check = nil; return }
            let parsed = await Task.detached(priority: .utility) { BrowserShield.check(myFilters: snapshot) }.value
            if !Task.isCancelled { check = parsed }
        }
    }
}
