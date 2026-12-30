import SwiftUI
import FileManagerCore

/// Every website, domain and page with its own settings, grouped by website.
struct ShieldSitesView: View {
    @ObservedObject var model: BrowserModel
    @State private var filter = ""

    var body: some View {
        let scopes = model.preferences.shield.scopes.keys.compactMap(ShieldScope.init(key:))
            .filter { filter.isEmpty || $0.title.localizedCaseInsensitiveContains(filter) }
        let groups = Dictionary(grouping: scopes) { model.shieldSite(for: $0.host) }
        CardList(tint: BrowserSettingsPage.shields.tint) {
            ForEach(groups.keys.sorted(), id: \.self) { site in
                Section(site) {
                    ForEach(groups[site]!.sorted(), id: \.self) { scope in
                        NavigationLink { ShieldScopeDetailView(model: model, scope: scope) } label: {
                            RowLabel(scope.kindTitle + " · " + scope.title, detail: summary(model.preferences.shield.scopes[scope.key] ?? ShieldScopeSettings()),
                                     symbol: scope.symbol, tint: BrowserSettingsPage.shields.tint)
                        }
                        .swipeActions { SwipeRemove("Reset", symbol: "arrow.counterclockwise") { model.resetScope(scope, privately: false) } }
                    }
                }
            }
        }
        .overlay {
            if model.preferences.shield.scopes.isEmpty {
                EmptyState("No Site Settings", symbol: "shield", message: "Websites, domains and pages where you change a shield or add a rule appear here.", tint: BrowserSettingsPage.shields.tint)
            } else if scopes.isEmpty { NoResults(query: filter) }
        }
        .searchable(text: $filter, prompt: "Find a site").searchBeforeDone()
        .appNavigationTitle("Site Settings")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func summary(_ settings: ShieldScopeSettings) -> String {
        var parts: [String] = []
        if settings.shields == false { parts.append("Shields off") }
        for field in ShieldEffectiveSettings.Switch.components {
            if let value = settings.value(field) { parts.append(field.title + (value ? " on" : " off")) }
        }
        if settings.ruleCount > 0 { parts.append(settings.ruleCount == 1 ? "1 rule" : "\(settings.ruleCount) rules") }
        return parts.joined(separator: " · ")
    }
}

/// One saved scope: every switch as Default / On / Off, its rules, and adding more. Always edits saved settings.
struct ShieldScopeDetailView: View {
    @ObservedObject var model: BrowserModel
    let scope: ShieldScope
    @State private var adding: ShieldRuleDraft?
    @State private var question: Confirmation?

    var body: some View {
        let settings = model.scopeSettings(scope, privately: false)
        BrowserSettingsForm(scope.title, tint: BrowserSettingsPage.shields.tint) {
            BrowserPanelError(model: model)
            Section {
                SettingToggle("Shields", symbol: "shield.lefthalf.filled", isOn: Binding(get: { settings.shields != false }, set: { model.setShieldsUp($0, scope: scope, privately: false) }))
                ForEach(ShieldEffectiveSettings.Switch.components, id: \.self) { field in
                    if field == .popups {
                        Picker(selection: Binding(get: { settings.popups }, set: { model.setPopups($0, scope: scope, privately: false) })) {
                            Text("Default").tag(ShieldSitePopups?.none)
                            Text("Smart").tag(ShieldSitePopups?.some(.automatic))
                            Text("Allow").tag(ShieldSitePopups?.some(.allow))
                            Text("Block All").tag(ShieldSitePopups?.some(.block))
                        } label: { RowLabel(field.title, symbol: field.symbol) }
                    } else {
                        Picker(selection: Binding(get: { settings.value(field) }, set: { model.setShieldSwitch(field, $0, scope: scope, privately: false) })) {
                            Text("Default").tag(Bool?.none)
                            Text("On").tag(Bool?.some(true))
                            Text("Off").tag(Bool?.some(false))
                        } label: { RowLabel(field.title, symbol: field.symbol) }
                    }
                }
                Picker(selection: Binding(get: { methodChoice(settings) }, set: { model.setAntiAdblockMethod($0, scope: scope, privately: false) })) {
                    Text("Default").tag(ShieldAntiAdblockMethod?.none)
                    ForEach(ShieldAntiAdblockMethod.allCases, id: \.self) { method in Text(method.title).tag(ShieldAntiAdblockMethod?.some(method)) }
                } label: { RowLabel("Anti-adblock Method", symbol: "theatermasks.fill") }
            } header: { Text("Components") } footer: { Text("Default follows the wider setting (domain, website, then Settings).") }
            ShieldScopeRulesSection(model: model, scope: scope, privately: false)
            Section {
                Button { adding = ShieldRuleDraft(scopeIndex: 0, kind: .hide) } label: { RowLabel("Add a Rule", symbol: "plus") }
                Button { question = .resetting(scope, model, privately: false) } label: { RowLabel("Reset \(scope.kindTitle)", symbol: "arrow.counterclockwise", destructive: true) }
            }
        }
        .confirmation($question)
        .sheet(item: $adding) { draft in ShieldRuleEditor(model: model, scopes: [scope], draft: draft, privately: false) }
    }

    /// The method a scope chose, when it set any anti-adblock switch.
    private func methodChoice(_ settings: ShieldScopeSettings) -> ShieldAntiAdblockMethod? {
        guard settings.ads != nil || settings.antiAdblock != nil || settings.stealth != nil || settings.cloak != nil else { return nil }
        return ShieldAntiAdblockMethod(ShieldEffectiveSettings.resolve([(scope, settings)]))
    }
}
