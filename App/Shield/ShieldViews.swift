import SwiftUI
import FileManagerCore

// MARK: Toolbar

/// The address-bar button: a shield with the number of things stopped on this page.
struct ShieldButtonLabel: View {
    @ObservedObject var model: BrowserModel
    var tab: UUID?
    var body: some View {
        let id = tab ?? model.selectedTab
        let effective = model.shieldEffective(tab: id)
        let stats = model.shieldStats[id] ?? ShieldPageStats()
        let up = effective.shields
        let relaxed = up && ShieldEffectiveSettings.Switch.components.contains { $0 != .removeWall && !effective.value($0) }
        BrowserIcon(symbol: up ? (relaxed ? "shield.righthalf.filled" : "shield.lefthalf.filled") : "shield.slash",
                    count: up ? stats.total : 0, accented: up)
            .accessibilityLabel("Shields and site controls")
            .accessibilityValue(up ? "\(stats.total) blocked on this page" + (relaxed ? ", some shields relaxed" : "") : "Shields off for this site")
    }
}

// MARK: Site panel

/// Shield controls for the current page, at the top of the site panel: the master switch for the website,
/// a scope picker (website, domain, page) and every shield component, plus the page inspectors.
struct ShieldSiteSection: View {
    @ObservedObject var model: BrowserModel
    var close: () -> Void
    @State private var scopeIndex = 0

    var body: some View {
        let scopes = model.currentShieldScopes
        let effective = model.currentShieldEffective
        let site = scopes.first
        let privately = model.incognito
        if let site {
            let up = effective.shields
            Section {
                Toggle(isOn: Binding(get: { up }, set: { model.setShieldsUp($0, scope: effective.origins[.shields] ?? site) })) {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(up ? "Shields are up" : "Shields are down").font(.body.weight(.semibold))
                            Text(summary(effective, site: site.title)).font(.caption).foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: up ? "shield.lefthalf.filled" : "shield.slash").foregroundStyle(up ? Design.accent : .secondary).font(.title3)
                    }
                }
                .frame(minHeight: 52)
                .accessibilityIdentifier("shield.toggle")
                if up { ShieldStatsGrid(stats: model.currentShieldStats) }
            } header: {
                Text(site.title)
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    if model.shield.applying { Label("Applying your changes… open pages reload when they are ready.", systemImage: "hourglass") }
                    if privately { Text("Incognito: changes here last until the private session closes.") }
                }
            }
            if up {
                let index = min(scopeIndex, scopes.count - 1)
                let scope = scopes[index]
                Section {
                    Picker("Apply changes to", selection: $scopeIndex) {
                        ForEach(Array(scopes.enumerated()), id: \.offset) { offset, value in Text(value.kindTitle).tag(offset) }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("shield.scope")
                    ForEach(ShieldEffectiveSettings.Switch.components, id: \.self) { field in
                        ShieldSwitchRow(model: model, field: field, scope: scope, effective: effective, privately: privately)
                    }
                    ShieldMethodRow(model: model, scope: scope, effective: effective)
                } header: {
                    Text("Shields for " + scope.title).textCase(nil)
                } footer: {
                    Text("Changes apply to the \(scope.kindTitle.lowercased()) you pick and are remembered. A page setting beats its domain, and a domain setting beats its website.")
                }
                Section {
                    NavigationLink { ShieldRequestsView(model: model, scopes: scopes) } label: {
                        LabeledContent { Text(model.currentShieldTab?.requests.addresses.count.formatted() ?? "0") } label: {
                            Label("Blocked on This Page", systemImage: "network.slash")
                        }
                    }.frame(minHeight: 44).accessibilityIdentifier("shield.requests")
                    NavigationLink { ShieldHiddenInspector(model: model, scopes: scopes) } label: {
                        Label("Hidden on This Page", systemImage: "eye.slash")
                    }.frame(minHeight: 44).accessibilityIdentifier("shield.hiddenInspector")
                    NavigationLink { ShieldFixesView(model: model, scopes: scopes) } label: {
                        LabeledContent { Text(model.currentPageFixes.count.formatted()) } label: { Label("Page Fixes", systemImage: "wrench.and.screwdriver") }
                    }.frame(minHeight: 44)
                    NavigationLink { ShieldScopeRulesView(model: model, scopes: scopes) } label: {
                        Label("Rules for This Site", systemImage: "list.bullet.rectangle")
                    }.frame(minHeight: 44).accessibilityIdentifier("shield.rules")
                    Button {
                        close()
                        model.startZapper()
                    } label: { Label("Hide Elements on This Page", systemImage: "eye.slash.circle").frame(minHeight: 44) }
                        .accessibilityIdentifier("shield.hideElements")
                        .disabled(model.currentPageURL == nil)
                } header: { Text("This Page") }
                if let blocked = model.currentShieldTab?.blocked, !blocked.isEmpty {
                    Section("Blocked Pop-ups") {
                        ForEach(blocked.prefix(5)) { popup in
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(popup.url?.host ?? "Blank window").font(.subheadline.weight(.medium)).lineLimit(1)
                                    Text(popup.reason.title).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 8)
                                if popup.url != nil {
                                    Button("Open") { close(); model.openBlockedPopup(popup) }.buttonStyle(.bordered)
                                }
                            }.frame(minHeight: 44)
                        }
                    }
                }
            }
        }
    }

    /// What is actually stopped on the page, in one sentence.
    func summary(_ effective: ShieldEffectiveSettings, site: String) -> String {
        guard effective.shields else { return "Nothing is blocked on \(site)." }
        let off = ShieldEffectiveSettings.Switch.components.filter { $0 != .removeWall && !effective.value($0) }
        let method = ShieldAntiAdblockMethod(effective)
        let anti = method == .standard ? "" : " Anti-adblock: " + method.title + "."
        if off.isEmpty { return "Ads, trackers, pop-ups and redirects are blocked on \(site)." + anti }
        return "Relaxed: " + off.map { $0.title.lowercased() }.joined(separator: ", ") + " off." + anti
    }
}

/// One shield component for the page: shows the value in force and where it comes from; changing it saves
/// it on the chosen scope. A value set on a more specific scope is pointed out, with a way to clear it.
struct ShieldSwitchRow: View {
    @ObservedObject var model: BrowserModel
    let field: ShieldEffectiveSettings.Switch
    let scope: ShieldScope
    let effective: ShieldEffectiveSettings
    let privately: Bool

    var body: some View {
        let origin = effective.origins[field]
        let local = model.scopeSettings(scope, privately: privately).value(field)
        let overridden = origin.map { $0.rank > scope.rank || ($0.rank == scope.rank && $0 != scope) } ?? false
        VStack(alignment: .leading, spacing: 4) {
            if field == .popups {
                Picker(selection: Binding(get: { effective.popups }, set: { model.setPopups($0, scope: scope) })) {
                    Text("Smart").tag(ShieldSitePopups.automatic)
                    Text("Allow").tag(ShieldSitePopups.allow)
                    Text("Block All").tag(ShieldSitePopups.block)
                } label: { label }
                .accessibilityIdentifier("shield.popups")
            } else {
                Toggle(isOn: Binding(get: { effective.value(field) }, set: { model.setShieldSwitch(field, $0, scope: scope) })) { label }
                    .accessibilityIdentifier("shield.switch." + field.rawValue)
            }
            if let note = note(origin: origin, overridden: overridden) {
                Text(note).font(.caption2).foregroundStyle(overridden ? .orange : .secondary).padding(.leading, 40)
            }
        }
        .frame(minHeight: 48)
        .contextMenu {
            if local != nil { Button("Use \(scope.kindTitle == "Website" ? "Default" : "Wider Setting")", systemImage: "arrow.uturn.backward") { model.setShieldSwitch(field, nil, scope: scope) } }
            if overridden, let origin { Button("Clear \(origin.kindTitle) Setting", systemImage: "xmark.circle") { model.setShieldSwitch(field, nil, scope: origin) } }
        }
    }

    private var label: some View {
        Label {
            VStack(alignment: .leading, spacing: 1) {
                Text(field.title)
                Text(field.detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        } icon: { Image(systemName: field.symbol).foregroundStyle(Design.accent) }
    }

    private func note(origin: ShieldScope?, overridden: Bool) -> String? {
        guard let origin else { return nil }
        if overridden { return "Set on \(origin.kindTitle.lowercased()) \(origin.title), which wins here" }
        if origin == scope { return "Set for this \(scope.kindTitle.lowercased())" }
        return "From \(origin.kindTitle.lowercased()) \(origin.title)"
    }
}

/// How the page defeats ad-blocker detection: one method, chosen for the picked scope, or being tried.
struct ShieldMethodRow: View {
    @ObservedObject var model: BrowserModel
    let scope: ShieldScope
    let effective: ShieldEffectiveSettings

    var body: some View {
        let method = ShieldAntiAdblockMethod(effective)
        let site = model.currentShieldScopes.first?.key ?? ""
        let trying = model.antiAdblockTrial[site]
        let origin = model.antiAdblockOrigin(effective)
        VStack(alignment: .leading, spacing: 4) {
            Picker(selection: Binding(get: { trying ?? method }, set: { model.setAntiAdblockMethod($0, scope: scope) })) {
                ForEach(ShieldAntiAdblockMethod.allCases, id: \.self) { value in Text(value.title).tag(value) }
            } label: {
                Label {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Anti-adblock method")
                        Text((trying ?? method).detail).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                    }
                } icon: { Image(systemName: (trying ?? method).symbol).foregroundStyle(Design.accent) }
            }
            .accessibilityIdentifier("shield.method")
            if trying != nil {
                Text("Being tried for this session after a wall. Pick it to keep it.").font(.caption2).foregroundStyle(.orange).padding(.leading, 40)
            } else if let origin {
                Text(origin.rank > scope.rank ? "Set on \(origin.kindTitle.lowercased()) \(origin.title), which wins here" : origin == scope ? "Set for this \(scope.kindTitle.lowercased())" : "From \(origin.kindTitle.lowercased()) \(origin.title)")
                    .font(.caption2).foregroundStyle(origin.rank > scope.rank ? .orange : .secondary).padding(.leading, 40)
            }
        }
        .frame(minHeight: 48)
        .contextMenu {
            Button("Use Wider Setting", systemImage: "arrow.uturn.backward") { model.setAntiAdblockMethod(nil, scope: scope) }
        }
    }
}

struct ShieldStatsGrid: View {
    let stats: ShieldPageStats
    var body: some View {
        let items: [(String, String, Int)] = [
            ("Requests", "network.slash", stats.requests), ("Pop-ups", "macwindow.badge.plus", stats.popups),
            ("Redirects", "arrow.uturn.left", stats.redirects), ("Overlays", "hand.tap", stats.overlays),
            ("Autoplay", "speaker.slash", stats.autoplay), ("Hidden", "eye.slash", stats.hidden)
        ]
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 8)], spacing: 8) {
            ForEach(items, id: \.0) { title, symbol, value in
                VStack(alignment: .leading, spacing: 4) {
                    Image(systemName: symbol).font(.footnote.weight(.semibold)).foregroundStyle(value > 0 ? Design.accent : .secondary)
                    Text(value.formatted()).font(.title3.weight(.semibold)).monospacedDigit().contentTransition(.numericText())
                    Text(title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                .frame(maxWidth: .infinity, minHeight: 64, alignment: .leading)
                .padding(10)
                .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(title): \(value)")
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("shield.stats")
    }
}

/// An error raised while a browser panel is open; the browser's own alert waits until panels close,
/// and closing a panel clears it, so panels show it themselves.
struct BrowserPanelError: View {
    @ObservedObject var model: BrowserModel
    var body: some View {
        if let error = model.error {
            Section {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Button("Dismiss", systemImage: "xmark") { model.error = nil }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
                .accessibilityIdentifier("browser.panelError")
            }
        }
    }
}

// MARK: Scope menus

/// "Allow on Page / Domain / Website" style menu entries for one action.
struct ShieldScopeMenu: View {
    let title: String
    let systemImage: String
    let scopes: [ShieldScope]
    var role: ButtonRole?
    let action: (ShieldScope) -> Void

    var body: some View {
        Menu {
            ForEach(scopes.reversed(), id: \.self) { scope in
                Button(role: role) { action(scope) } label: { Label("On This " + scope.kindTitle, systemImage: icon(scope)) }
            }
        } label: { Label(title, systemImage: systemImage) }
    }

    private func icon(_ scope: ShieldScope) -> String {
        switch scope { case .site: "globe"; case .host: "server.rack"; case .page: "doc.text" }
    }
}

// MARK: Inspectors

/// Requests the lists blocked on this page, grouped by host, each with allow actions per scope.
struct ShieldRequestsView: View {
    @ObservedObject var model: BrowserModel
    let scopes: [ShieldScope]

    var body: some View {
        let log = model.currentShieldTab?.requests ?? ShieldRequestLog()
        let groups = log.byHost
        List {
            if model.incognito {
                Section { Label("Allowing requests saves a rule, so it is available in regular sessions only. You can still relax request blocking for this page.", systemImage: "info.circle").font(.footnote).foregroundStyle(.secondary) }
            }
            if model.shield.applying {
                Section { Label("Applying your changes… the page reloads when they are ready.", systemImage: "hourglass").foregroundStyle(.secondary) }
            }
            ForEach(groups, id: \.host) { group in
                Section {
                    ForEach(group.addresses.prefix(30), id: \.self) { address in
                        let count = log.counts[address] ?? 1
                        HStack(alignment: .firstTextBaseline) {
                            Text(path(address)).font(.footnote.monospaced()).lineLimit(2).truncationMode(.middle)
                            Spacer(minLength: 6)
                            if count > 1 { Text("×\(count)").font(.caption).foregroundStyle(.secondary).monospacedDigit() }
                        }
                        .frame(minHeight: 40)
                        .contextMenu {
                            if !model.incognito {
                                ShieldScopeMenu(title: "Allow This Address", systemImage: "checkmark.circle", scopes: scopes) { scope in
                                    model.changeScope(scope, privately: false) { $0.allow = ($0.allow ?? []) + [address] }
                                }
                            }
                            Button("Copy Address", systemImage: "doc.on.doc") { UIPasteboard.general.string = address }
                        }
                    }
                } header: {
                    HStack {
                        Text(group.host).textCase(nil).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                        Spacer()
                        Text(group.count.formatted() + " blocked").textCase(nil)
                        if !model.incognito {
                            ShieldScopeMenu(title: "Allow", systemImage: "checkmark.circle", scopes: scopes) { scope in
                                model.changeScope(scope, privately: false) { $0.allow = ($0.allow ?? []) + ["||" + group.host + "^"] }
                            }
                            .labelStyle(.titleAndIcon).font(.subheadline).textCase(nil)
                            .accessibilityIdentifier("shield.requests.allow")
                        }
                    }
                }
            }
        }
        .overlay {
            if groups.isEmpty {
                ContentUnavailableView("Nothing blocked yet", systemImage: "network",
                                       description: Text("Requests the filter lists block on this page appear here. Reload the page to see all of them."))
            }
        }
        .appNavigationTitle("Blocked on This Page")
    }

    private func path(_ address: String) -> String {
        guard let url = URL(string: address) else { return address }
        let path = url.path.isEmpty ? "/" : url.path
        return path + (url.query.map { "?" + $0 } ?? "")
    }
}

/// Elements hidden on this page (by lists or by the person), with show and hide actions per scope.
struct ShieldHiddenInspector: View {
    @ObservedObject var model: BrowserModel
    let scopes: [ShieldScope]
    @State private var items: [ShieldHiddenItem]?
    @State private var filter = ""

    var body: some View {
        List {
            if model.shield.applying {
                Section { Label("Applying your changes… the page reloads when they are ready.", systemImage: "hourglass").foregroundStyle(.secondary) }
            }
            if let items {
                let visible = filter.isEmpty ? items : items.filter { $0.selector.localizedCaseInsensitiveContains(filter) }
                ForEach(visible) { item in row(item) }
            }
        }
        .overlay {
            if items == nil { ProgressView("Looking at this page…") }
            else if items?.isEmpty == true {
                ContentUnavailableView("Nothing hidden", systemImage: "eye", description: Text("No element on this page is hidden by a filter or by you."))
            }
        }
        .searchable(text: $filter, prompt: "Filter selectors")
        .appNavigationTitle("Hidden on This Page")
        .task(id: model.shield.applying) { if !model.shield.applying { items = await model.inspectHiddenElements() } }
        .refreshable { items = await model.inspectHiddenElements() }
    }

    private func row(_ item: ShieldHiddenItem) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(item.selector).font(.footnote.monospaced()).lineLimit(3)
                Text(item.shown ? "Shown by you" : item.origin.rawValue).font(.caption).foregroundStyle(item.shown ? Design.accent : .secondary)
            }
            Spacer(minLength: 6)
            if item.count > 0 { Text(item.count.formatted()).font(.caption.weight(.semibold)).monospacedDigit().foregroundStyle(.secondary) }
        }
        .frame(minHeight: 44)
        .contextMenu {
            if item.origin == .yours {
                ShieldScopeMenu(title: "Stop Hiding", systemImage: "eye", scopes: scopes) { scope in
                    model.changeScope(scope) { $0.hide = ($0.hide ?? []).filter { $0 != item.selector } }
                }
            } else if item.shown {
                ShieldScopeMenu(title: "Hide Again", systemImage: "eye.slash", scopes: scopes) { scope in
                    model.changeScope(scope) { $0.show = ($0.show ?? []).filter { $0 != item.selector } }
                }
            } else {
                ShieldScopeMenu(title: "Show", systemImage: "eye", scopes: scopes) { scope in
                    model.changeScope(scope) { $0.show = ($0.show ?? []) + [item.selector] }
                }
            }
            Button("Copy Selector", systemImage: "doc.on.doc") { UIPasteboard.general.string = item.selector }
        }
    }
}

/// Page fixes (scriptlets) running here: list ones can be switched off per scope; your own can be removed.
struct ShieldFixesView: View {
    @ObservedObject var model: BrowserModel
    let scopes: [ShieldScope]
    @State private var adding: ShieldRuleDraft?

    var body: some View {
        let fixes = model.currentPageFixes
        List {
            Section {
                ForEach(fixes.indices, id: \.self) { index in
                    let fix = fixes[index]
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(fix.call.text).font(.footnote.monospaced()).lineLimit(3)
                            Text(fix.yours ? "Your fix" : (fix.disabled ? "Off here" : "From filter lists")).font(.caption)
                                .foregroundStyle(fix.disabled ? .orange : .secondary)
                        }
                        Spacer(minLength: 6)
                    }
                    .frame(minHeight: 44)
                    .contextMenu {
                        if fix.yours {
                            ShieldScopeMenu(title: "Remove", systemImage: "trash", scopes: scopes, role: .destructive) { scope in
                                model.changeScope(scope) { $0.fixes = ($0.fixes ?? []).filter { ShieldUserRules.fixCall($0) != fix.call } }
                            }
                        } else if fix.disabled {
                            ShieldScopeMenu(title: "Turn On", systemImage: "checkmark.circle", scopes: scopes) { scope in
                                model.changeScope(scope) { $0.disabledFixes = ($0.disabledFixes ?? []).filter { ShieldUserRules.fixCall($0) != fix.call } }
                            }
                        } else {
                            ShieldScopeMenu(title: "Turn Off", systemImage: "xmark.circle", scopes: scopes) { scope in
                                model.changeScope(scope) { $0.disabledFixes = ($0.disabledFixes ?? []) + [fix.call.text] }
                            }
                        }
                        Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = "+js(" + fix.call.text + ")" }
                    }
                }
            } footer: {
                Text("Page fixes are small built-in behaviors (for example “set-constant, adsBlocked, false”) that defeat anti-adblock walls and pop-unders. Touch and hold one to switch it off here.")
            }
            Section {
                Button { adding = ShieldRuleDraft(scopeIndex: 0, kind: .fix) } label: { Label("Add a Page Fix", systemImage: "plus.circle") }.frame(minHeight: 44)
            }
        }
        .overlay { if fixes.isEmpty { ContentUnavailableView("No page fixes here", systemImage: "wrench.and.screwdriver") } }
        .appNavigationTitle("Page Fixes")
        .sheet(item: $adding) { draft in ShieldRuleEditor(model: model, scopes: scopes, draft: draft) }
    }
}

// MARK: Rules

/// A rule being written in the editor.
struct ShieldRuleDraft: Identifiable {
    enum Kind: String, CaseIterable, Identifiable {
        case allow, block, hide, show, fix, disableFix
        var id: String { rawValue }
        var title: String {
            switch self {
            case .allow: "Allow requests"
            case .block: "Block requests"
            case .hide: "Hide elements"
            case .show: "Show elements"
            case .fix: "Add a page fix"
            case .disableFix: "Turn off a page fix"
            }
        }
        var placeholder: String {
            switch self {
            case .allow, .block: "ads.example.com, https://… or ||cdn.example/ads/*"
            case .hide, .show: ".ad-banner, #sponsored > div"
            case .fix, .disableFix: "set, adsBlocked, false"
            }
        }
        var help: String {
            switch self {
            case .allow: "A domain, an exact address, or an Adblock Plus pattern. Allowed requests are never blocked by the lists on the pages this rule covers."
            case .block: "Blocked on the pages this rule covers, whatever the lists say."
            case .hide: "A CSS selector. Matching elements are hidden on the pages this rule covers."
            case .show: "A CSS selector a filter list hides. It stays visible on the pages this rule covers."
            case .fix: "A scriptlet in uBlock Origin syntax, with or without +js( ). Available: set-constant, abort-on-property-read, abort-current-script, prevent-setTimeout, prevent-window-open, remove-attr, json-prune, prevent-fetch, and more."
            case .disableFix: "The page fix to switch off, as the Page Fixes list shows it."
            }
        }
        var symbol: String {
            switch self {
            case .allow: "checkmark.circle"
            case .block: "nosign"
            case .hide: "eye.slash"
            case .show: "eye"
            case .fix: "wrench.and.screwdriver"
            case .disableFix: "xmark.circle"
            }
        }
        var keyPath: WritableKeyPath<ShieldScopeSettings, [String]?> {
            switch self {
            case .allow: \.allow
            case .block: \.block
            case .hide: \.hide
            case .show: \.show
            case .fix: \.fixes
            case .disableFix: \.disabledFixes
            }
        }
        /// The canonical value, or nil when it is not valid.
        func validate(_ text: String) -> String? {
            switch self {
            case .allow, .block: ShieldUserRules.requestPattern(text)
            case .hide, .show: ShieldUserRules.selector(text)
            case .fix, .disableFix: ShieldUserRules.fix(text)
            }
        }
        /// Request rules compile into WebKit's lists on disk, so Incognito cannot add them.
        var savedOnly: Bool { self == .allow || self == .block }
    }

    let id = UUID()
    var scopeIndex: Int
    var kind: Kind
    var value = ""
    var customPath = ""
}

/// Adds one rule to a website, domain, page (or every page under a path).
struct ShieldRuleEditor: View {
    @ObservedObject var model: BrowserModel
    let scopes: [ShieldScope]
    @State var draft: ShieldRuleDraft
    /// nil: the current session decides (Incognito keeps rules in memory); false: always saved.
    var privately: Bool? = nil
    @State private var profileAtOpen: UUID?
    @State private var couldNotSave = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Where") {
                    Picker("Applies to", selection: $draft.scopeIndex) {
                        ForEach(Array(scopes.enumerated()), id: \.offset) { offset, scope in Text(scope.kindTitle + " · " + scope.title).tag(offset) }
                        if let host = scopes.dropFirst().first?.host { Text("Pages under a path on " + host).tag(scopes.count) }
                    }
                    .pickerStyle(.inline).labelsHidden()
                    if draft.scopeIndex == scopes.count {
                        TextField("/videos/", text: $draft.customPath)
                            .font(.body.monospaced()).textInputAutocapitalization(.never).autocorrectionDisabled().frame(minHeight: 44)
                    }
                }
                Section {
                    Picker("Rule", selection: $draft.kind) {
                        ForEach(ShieldRuleDraft.Kind.allCases) { kind in Label(kind.title, systemImage: kind.symbol).tag(kind) }
                    }
                    TextField(draft.kind.placeholder, text: $draft.value, axis: .vertical)
                        .font(.body.monospaced()).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .lineLimit(1...4).frame(minHeight: 44)
                        .accessibilityIdentifier("shield.rule.value")
                } header: { Text("Rule") } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(draft.kind.help)
                        if let problem { Text(problem).foregroundStyle(.orange) }
                        else if couldNotSave { Text("This rule could not be saved. Check the current session and its rule limit.").foregroundStyle(.orange) }
                    }
                }
            }
            .appNavigationTitle("New Rule")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Add", action: save).disabled(problem != nil || draft.value.isEmpty) }
            }
        }
        .onAppear { if profileAtOpen == nil { profileAtOpen = model.selectedSession } }
        .presentationDetents([.medium, .large])
    }

    private var scope: ShieldScope? {
        if scopes.indices.contains(draft.scopeIndex) { return scopes[draft.scopeIndex] }
        guard draft.scopeIndex == scopes.count else { return nil }
        guard let host = scopes.dropFirst().first?.host else { return nil }
        var path = draft.customPath.trimmingCharacters(in: .whitespaces)
        if !path.hasPrefix("/") { path = "/" + path }
        if !path.hasSuffix("*") { path += "*" }
        return ShieldScope(key: host + (path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.union(["*"])) ?? path))
    }

    private var problem: String? {
        guard !draft.value.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        if scope == nil { return "Enter a path that starts with /." }
        if !BrowserModel.editableRule(draft.kind.keyPath, privately: privately ?? model.incognito) { return "Request rules are saved, so add them in a regular session." }
        return draft.kind.validate(draft.value) == nil ? "This is not a valid \(draft.kind == .hide || draft.kind == .show ? "CSS selector" : draft.kind.savedOnly ? "request pattern" : "page fix")." : nil
    }

    private func save() {
        guard let owner = profileAtOpen, let scope, let value = draft.kind.validate(draft.value) else { return }
        let changed = model.editRuleValues(draft.kind.keyPath, scope: scope, privately: privately ?? model.incognito, owner: owner) {
            if !$0.contains(value) { $0.append(value) }
        }
        if changed { dismiss() } else { couldNotSave = true }
    }
}

/// Every rule and switch set on the scopes around this page, editable, plus adding new rules.
struct ShieldScopeRulesView: View {
    @ObservedObject var model: BrowserModel
    let scopes: [ShieldScope]
    @State private var adding: ShieldRuleDraft?

    var body: some View {
        let host = scopes.dropFirst().first?.host ?? ""
        let pagePrefixes = model.shieldScopes(for: model.controlPageURL, privately: model.incognito).filter(\.isPrefix)
        let all = (scopes + pagePrefixes + otherPages(host: host)).reduce(into: [ShieldScope]()) { if !$0.contains($1) { $0.append($1) } }
        List {
            ForEach(all, id: \.self) { scope in
                ShieldScopeRulesSection(model: model, scope: scope, privately: model.incognito)
            }
            Section {
                Button { adding = ShieldRuleDraft(scopeIndex: 0, kind: .hide) } label: { Label("Add a Rule", systemImage: "plus.circle") }
                    .frame(minHeight: 44).accessibilityIdentifier("shield.rules.add")
            } footer: {
                Text("Rules use the website, domain or page you pick. Advanced filters in uBlock Origin syntax go in Settings › Shields › My Filters.")
            }
        }
        .appNavigationTitle("Rules for This Site")
        .sheet(item: $adding) { draft in ShieldRuleEditor(model: model, scopes: scopes, draft: draft) }
    }

    /// Saved page scopes on the same domain (other pages of the site).
    private func otherPages(host: String) -> [ShieldScope] {
        let keys = Set(model.preferences.shield.scopes.keys).union(model.incognito ? Set(model.incognitoScopes.keys) : [])
        return keys.filter { $0.hasPrefix(host + "/") }.compactMap(ShieldScope.init(key:)).sorted()
    }
}

/// One scope's switches and rules, each removable.
struct ShieldScopeRulesSection: View {
    @ObservedObject var model: BrowserModel
    let scope: ShieldScope
    let privately: Bool

    var body: some View {
        let settings = model.scopeSettings(scope, privately: privately), owner = model.selectedSession
        let switches = ShieldEffectiveSettings.Switch.allCases.compactMap { field in settings.value(field).map { (field, $0) } }
        Section {
            if settings.isEmpty {
                Text("Nothing set — uses the wider settings.").font(.footnote).foregroundStyle(.secondary).frame(minHeight: 36)
            }
            ForEach(switches, id: \.0) { field, value in
                HStack {
                    Label(field.title, systemImage: field.symbol)
                    Spacer()
                    Text(field == .popups ? (settings.popups == .block ? "Block All" : value ? "Smart" : "Allow") : value ? "On" : "Off").foregroundStyle(.secondary)
                }
                .frame(minHeight: 40)
                .swipeActions { Button("Clear", systemImage: "xmark", role: .destructive) { model.setShieldSwitch(field, nil, scope: scope, privately: privately) } }
            }
            ForEach(ShieldRuleDraft.Kind.allCases) { kind in
                let writable = BrowserModel.editableRule(kind.keyPath, privately: privately)
                ForEach(settings[keyPath: kind.keyPath] ?? [], id: \.self) { value in
                    VStack(alignment: .leading, spacing: 2) {
                        Label(kind.title, systemImage: kind.symbol).font(.caption).foregroundStyle(.secondary)
                        Text(value).font(.footnote.monospaced()).lineLimit(3)
                        if !writable {
                            Label("Saved rule · Read-only in Private Browsing", systemImage: "lock")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    .frame(minHeight: 44, alignment: .leading)
                    .swipeActions {
                        if writable {
                            Button("Delete", systemImage: "trash", role: .destructive) {
                                model.editRuleValues(kind.keyPath, scope: scope, privately: privately, owner: owner) { $0.removeAll { $0 == value } }
                            }
                        }
                    }
                    .contextMenu { Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = value } }
                }
            }
        } header: {
            HStack {
                Text(scope.kindTitle + " · " + scope.title).textCase(nil)
                Spacer()
                if !settings.isEmpty {
                    Button("Reset", role: .destructive) { model.resetScope(scope, privately: privately) }.font(.subheadline).textCase(nil)
                }
            }
        }
    }
}

// MARK: Banner and picker over the page

/// What the shield just did, over the top of the page, with the obvious follow-up actions.
struct ShieldBanner: View {
    @ObservedObject var model: BrowserModel
    let notice: ShieldNotice

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).font(.body.weight(.semibold)).foregroundStyle(Design.accent).accessibilityHidden(true)
            Text(text).font(.subheadline.weight(.medium)).lineLimit(2).multilineTextAlignment(.leading)
            Spacer(minLength: 4)
            actions
            Button(action: model.dismissShieldNotice) {
                Image(systemName: "xmark").font(.footnote.weight(.bold)).foregroundStyle(.secondary).frame(width: 36, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.pressCard)
            .accessibilityLabel("Dismiss")
        }
        .padding(.leading, 16).padding(.trailing, 4).padding(.vertical, 4)
        .frame(maxWidth: 680)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .shadow(color: .black.opacity(0.12), radius: 14, y: 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("shield.banner")
    }

    private var symbol: String {
        switch notice.kind {
        case .popups: "macwindow.badge.plus"
        case .redirect: "arrow.uturn.left.circle"
        case .wall: "theatermasks"
        }
    }

    private var text: String {
        switch notice.kind {
        case .popups(let count, let site, _): count == 1 ? "Blocked a pop-up from \(site)" : "Blocked \(count) pop-ups from \(site)"
        case .redirect(let url): "Stopped a redirect to \(url.host ?? "another site")"
        case .wall(let site, let trying): trying.map { "\(site) asked to disable the ad blocker. Trying \($0.title)…" } ?? "\(site) is asking to disable the ad blocker"
        }
    }

    @ViewBuilder private var actions: some View {
        switch notice.kind {
        case .popups(_, let site, let last):
            if last != nil {
                Button("Open") { model.openBlockedPopup() }.buttonStyle(.bordered).controlSize(.small)
                    .accessibilityIdentifier("shield.banner.open")
            }
            Button("Always Allow") { model.setPopups(.allow, scope: .site(site)); model.dismissShieldNotice() }
                .buttonStyle(.bordered).controlSize(.small).accessibilityIdentifier("shield.banner.allow")
        case .redirect(let url):
            Button("Go There") { model.dismissShieldNotice(); model.navigate(url.absoluteString) }.buttonStyle(.bordered).controlSize(.small)
        case .wall(let site, let trying):
            if trying != nil {
                Button("Keep") { model.keepAntiAdblockMethod(site: site) }.buttonStyle(.bordered).controlSize(.small).accessibilityIdentifier("shield.banner.keepMethod")
                if let next = model.nextAntiAdblockMethod(site: site) {
                    Button("Try \(next.title)") { model.tryAntiAdblockMethod(next, site: site) }.buttonStyle(.bordered).controlSize(.small)
                }
                Button("Undo") { model.undoAntiAdblockTrial(site: site) }.buttonStyle(.bordered).controlSize(.small)
            } else {
                Button("Remove Wall") { model.removeWall() }.buttonStyle(.borderedProminent).controlSize(.small).accessibilityIdentifier("shield.banner.removeWall")
                Menu {
                    Button("Always Remove on \(site)", systemImage: "rectangle.on.rectangle.slash") { model.removeWall(always: true) }
                    Menu("Try a Method", systemImage: "theatermasks") {
                        ForEach(ShieldAntiAdblockMethod.allCases, id: \.self) { method in
                            Button(method.title, systemImage: method.symbol) { model.tryAntiAdblockMethod(method, site: site) }
                        }
                    }
                    Button("Turn Off Ad Blocking on \(site)", systemImage: "rectangle.slash") {
                        model.dismissShieldNotice()
                        model.changeScope(.site(site)) { $0.ads = false }
                    }
                } label: { Image(systemName: "ellipsis.circle").frame(width: 32, height: 32) }
                    .accessibilityLabel("More options for \(site)")
            }
        }
    }
}

/// The element picker's controls while "Hide Elements" is on.
struct ShieldZapperBar: View {
    @ObservedObject var model: BrowserModel
    let state: ShieldZapper

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "eye.slash").foregroundStyle(Design.accent).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(state.label ?? "Tap anything on the page to hide it").font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                Menu {
                    Picker("Save for", selection: Binding(get: { state.scope }, set: { model.setZapperScope($0) })) {
                        ForEach(model.currentShieldScopes, id: \.self) { scope in Text("This " + scope.kindTitle + " · " + scope.title).tag(scope) }
                    }
                } label: { Label(state.scope.kindTitle, systemImage: "scope").font(.subheadline) }
                    .accessibilityLabel("Save hidden elements for \(state.scope.title)")
                Button("Done") { model.stopZapper() }.buttonStyle(.borderedProminent).controlSize(.regular)
                    .accessibilityIdentifier("shield.zapper.done")
                    .keyboardShortcut(.cancelAction)
            }
            HStack(spacing: 8) {
                Button { model.zapperCommand("parent") } label: { Label("Larger", systemImage: "arrow.up.left.and.arrow.down.right").frame(maxWidth: .infinity, minHeight: 36) }
                    .accessibilityHint("Selects the element around this one")
                Button { model.zapperCommand("child") } label: { Label("Smaller", systemImage: "arrow.down.right.and.arrow.up.left").frame(maxWidth: .infinity, minHeight: 36) }
                Button(role: .destructive, action: model.hideZapperSelection) { Label("Hide", systemImage: "eye.slash").frame(maxWidth: .infinity, minHeight: 36) }
                    .accessibilityIdentifier("shield.zapper.hide")
                    .keyboardShortcut(.defaultAction)
            }
            .buttonStyle(.bordered)
            .disabled(state.selector == nil)
        }
        .padding(14)
        .frame(maxWidth: 600)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
        .shadow(color: .black.opacity(0.14), radius: 16, y: 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("shield.zapper")
    }

    private var detail: String {
        var parts: [String] = []
        if state.selector != nil { parts.append(state.matches == 1 ? "1 match on this page" : "\(state.matches) matches on this page") }
        if state.hidden > 0 { parts.append("\(state.hidden) hidden") }
        if parts.isEmpty { parts.append("Hidden elements stay hidden on this \(state.scope.kindTitle.lowercased())") }
        return parts.joined(separator: " · ")
    }
}

/// Shown instead of a page a filter list marks as malware, a scam or an ad server.
struct ShieldBlockedPage: View {
    @ObservedObject var model: BrowserModel
    let url: URL
    var body: some View {
        ZStack {
            Color(uiColor: .systemBackground)
            ContentUnavailableView {
                Label("Shields blocked this page", systemImage: "exclamationmark.shield")
            } description: {
                Text("\(url.host ?? "This site") is on a filter list of scam, malware or ad sites. Opening it turns off request blocking for this domain; the other shields stay on.")
            } actions: {
                Button("Go Back", systemImage: "chevron.left") { model.goBack() }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .disabled(!model.canGoBack(model.selectedTab))
                Button("Open Anyway", role: .destructive, action: model.openBlockedPage).controlSize(.large)
                    .accessibilityIdentifier("shield.openBlocked")
            }
        }
    }
}

// MARK: Settings

struct ShieldSettingsSection: View {
    @ObservedObject var model: BrowserModel
    @ObservedObject var shield: BrowserShield

    var body: some View {
        let settings = model.preferences.shield
        let on = ShieldEffectiveSettings.Switch.components.filter { $0 != .removeWall }
        let enabled = on.count { settings.defaults.value($0) ?? true }
        Section {
            NavigationLink { ShieldDefaultsView(model: model) } label: {
                LabeledContent("Shield Components", value: "\(enabled) of \(on.count) on")
            }
            .frame(minHeight: 44).accessibilityIdentifier("shield.settings.components")
            NavigationLink { ShieldListsView(model: model, shield: shield) } label: {
                LabeledContent("Filter Lists", value: listSummary)
            }
            .frame(minHeight: 44).accessibilityIdentifier("browser.shieldLists")
            NavigationLink { ShieldMyFiltersView(model: model) } label: {
                LabeledContent("My Filters", value: settings.myFilters.isEmpty ? "None" : "\(settings.myFilters.split(separator: "\n").count) lines")
            }
            .frame(minHeight: 44).accessibilityIdentifier("shield.settings.myFilters")
            NavigationLink { ShieldSitesView(model: model) } label: {
                LabeledContent("Site Settings", value: settings.scopes.count.formatted())
            }
            .frame(minHeight: 44)
            LabeledContent("Blocked since install", value: model.shieldTotal.formatted())
        } header: {
            Text("Shields")
        } footer: {
            Text("Filter lists are compiled on this iPad; nothing about your browsing is sent anywhere.")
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

/// The browser-wide value of every shield component and the anti-adblock behavior.
struct ShieldDefaultsView: View {
    @ObservedObject var model: BrowserModel

    var body: some View {
        let defaults = model.preferences.shield.defaults
        Form {
            BrowserPanelError(model: model)
            Section {
                ForEach(ShieldEffectiveSettings.Switch.components, id: \.self) { field in
                    if field == .popups {
                        Picker(selection: Binding(get: { defaults.popups ?? .automatic }, set: { model.setDefaultPopups($0) })) {
                            Text("Smart").tag(ShieldSitePopups.automatic)
                            Text("Allow").tag(ShieldSitePopups.allow)
                            Text("Block All").tag(ShieldSitePopups.block)
                        } label: { label(field) }
                        .frame(minHeight: 48)
                    } else {
                        Toggle(isOn: Binding(get: { defaults.value(field) ?? true }, set: { model.setShieldDefault(field, $0) })) { label(field) }
                            .frame(minHeight: 48)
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
                } label: { Label("Method", systemImage: "theatermasks") }
                .frame(minHeight: 44)
                Toggle("Watch for ad-blocker walls", isOn: Binding(get: { model.preferences.shield.detectWalls }, set: { value in model.changeShieldSettings { $0.detectWalls = value } }))
                    .frame(minHeight: 44)
                Toggle("Try other methods automatically", isOn: Binding(get: { model.preferences.shield.autoEscalate }, set: { value in model.changeShieldSettings { $0.autoEscalate = value } }))
                    .frame(minHeight: 44)
                    .disabled(!model.preferences.shield.detectWalls)
            } header: { Text("Anti-Adblock") } footer: {
                Text("Methods: " + ShieldAntiAdblockMethod.allCases.map { $0.title + " — " + $0.detail }.joined(separator: " ") + " When a page still asks you to disable the ad blocker, the shield reloads it with the next method (once each, for this session) and offers to keep the one that works, remove the wall or relax the site.")
            }
        }
        .appNavigationTitle("Shield Components")
    }

    private func label(_ field: ShieldEffectiveSettings.Switch) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 1) {
                Text(field.title)
                Text(field.detail).font(.caption).foregroundStyle(.secondary)
            }
        } icon: { Image(systemName: field.symbol).foregroundStyle(Design.accent) }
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
        Form {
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
                    LabeledContent("Network rules", value: (check.networkRules + check.exceptionRules).formatted())
                    LabeledContent("Element hiding", value: check.cosmeticSelectors.formatted())
                    LabeledContent("Page fixes", value: (check.scriptlets + check.procedural).formatted())
                    if check.unsupported > 0 { LabeledContent("Skipped (unsupported)", value: check.unsupported.formatted()).foregroundStyle(.orange) }
                }
            }
            Section {
                Button("Save and Apply") { focused = false; model.setMyFilters(text) }
                    .disabled(text == model.preferences.shield.myFilters).frame(minHeight: 44)
                    .accessibilityIdentifier("shield.myFilters.save")
                Button("Revert", role: .destructive) { text = model.preferences.shield.myFilters }
                    .disabled(text == model.preferences.shield.myFilters).frame(minHeight: 44)
            } footer: {
                Text("Saving compiles your filters with the lists in the background; open pages pick them up when they reload.")
            }
        }
        .appNavigationTitle("My Filters")
        .onAppear { if !loaded { text = model.preferences.shield.myFilters; loaded = true } }
        .task(id: text) {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            let snapshot = text
            check = snapshot.isEmpty ? nil : await Task.detached(priority: .userInitiated) { BrowserShield.check(myFilters: snapshot) }.value
        }
    }
}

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
        Form {
            BrowserPanelError(model: model)
            Section {
                status
                Button {
                    Task { await model.updateFilterLists() }
                } label: {
                    HStack {
                        Label("Update Now", systemImage: "arrow.clockwise")
                        Spacer()
                        if shield.updating { ProgressView() }
                    }.frame(minHeight: 44)
                }
                .disabled(shield.updating)
                .accessibilityIdentifier("shield.lists.update")
                Toggle("Update weekly", isOn: Binding(get: { settings.autoUpdate }, set: { value in model.changeShieldSettings { $0.autoUpdate = value } }))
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
                    if adding { ProgressView() }
                    else {
                        Button("Add", action: add).disabled(address.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            } header: { Text("Add a List") } footer: {
                Text("Adblock Plus, uBlock Origin and AdGuard lists work. Unsupported rules are skipped; lists never run their own code.")
            }
        }
        .appNavigationTitle("Filter Lists")
    }

    @ViewBuilder private var status: some View {
        switch shield.phase {
        case .compiling(let done, let total):
            HStack(spacing: 12) {
                ProgressView(value: Double(done), total: Double(max(1, total)))
                Text("Preparing filter lists…").font(.subheadline)
            }.frame(minHeight: 44)
        case .loading:
            HStack(spacing: 12) { ProgressView(); Text("Loading filter lists…").font(.subheadline) }.frame(minHeight: 44)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
        case .ready, .idle:
            if let statistics = shield.statistics {
                LabeledContent("Active filters", value: (statistics.networkRules + statistics.exceptionRules + statistics.cosmeticSelectors).formatted())
                LabeledContent("Page fixes", value: (statistics.scriptlets + statistics.procedural).formatted())
                if statistics.unsupported > 0 { LabeledContent("Skipped (unsupported)", value: statistics.unsupported.formatted()) }
            } else {
                LabeledContent("Active filters", value: "—")
            }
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
            if list.custom { Button("Remove", systemImage: "trash", role: .destructive) { model.removeFilterList(list.id) } }
        }
    }

    private func version(_ list: ShieldListInfo, state: ShieldListState?) -> String {
        let blocks = switch list.group { case .ads: "Blocks ads"; case .trackers: "Blocks trackers"; case .malware: "Blocks dangerous sites" }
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

/// Every website, domain and page with its own settings, grouped by website.
struct ShieldSitesView: View {
    @ObservedObject var model: BrowserModel
    @State private var filter = ""

    var body: some View {
        let scopes = model.preferences.shield.scopes.keys.compactMap(ShieldScope.init(key:))
            .filter { filter.isEmpty || $0.title.localizedCaseInsensitiveContains(filter) }
        let groups = Dictionary(grouping: scopes) { model.shieldSite(for: $0.host) }
        List {
            ForEach(groups.keys.sorted(), id: \.self) { site in
                Section(site) {
                    ForEach(groups[site]!.sorted(), id: \.self) { scope in
                        NavigationLink { ShieldScopeDetailView(model: model, scope: scope) } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(scope.kindTitle + " · " + scope.title).font(.body.weight(.medium)).lineLimit(1)
                                Text(summary(model.preferences.shield.scopes[scope.key] ?? ShieldScopeSettings())).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }.frame(minHeight: 44)
                        }
                        .swipeActions { Button("Reset", systemImage: "arrow.counterclockwise", role: .destructive) { model.resetScope(scope, privately: false) } }
                    }
                }
            }
        }
        .overlay {
            if model.preferences.shield.scopes.isEmpty {
                ContentUnavailableView("No site settings", systemImage: "shield",
                                       description: Text("Websites, domains and pages where you change a shield or add a rule appear here."))
            }
        }
        .searchable(text: $filter, prompt: "Find a site")
        .appNavigationTitle("Site Settings")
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

    var body: some View {
        let settings = model.scopeSettings(scope, privately: false)
        Form {
            BrowserPanelError(model: model)
            Section {
                Toggle("Shields", isOn: Binding(get: { settings.shields != false }, set: { model.setShieldsUp($0, scope: scope, privately: false) }))
                    .frame(minHeight: 44)
                ForEach(ShieldEffectiveSettings.Switch.components, id: \.self) { field in
                    if field == .popups {
                        Picker(field.title, selection: Binding(get: { settings.popups }, set: { model.setPopups($0, scope: scope, privately: false) })) {
                            Text("Default").tag(ShieldSitePopups?.none)
                            Text("Smart").tag(ShieldSitePopups?.some(.automatic))
                            Text("Allow").tag(ShieldSitePopups?.some(.allow))
                            Text("Block All").tag(ShieldSitePopups?.some(.block))
                        }
                    } else {
                        Picker(selection: Binding(get: { settings.value(field) }, set: { model.setShieldSwitch(field, $0, scope: scope, privately: false) })) {
                            Text("Default").tag(Bool?.none)
                            Text("On").tag(Bool?.some(true))
                            Text("Off").tag(Bool?.some(false))
                        } label: { Label(field.title, systemImage: field.symbol) }
                    }
                }
                Picker(selection: Binding(get: { methodChoice(settings) }, set: { model.setAntiAdblockMethod($0, scope: scope, privately: false) })) {
                    Text("Default").tag(ShieldAntiAdblockMethod?.none)
                    ForEach(ShieldAntiAdblockMethod.allCases, id: \.self) { method in Text(method.title).tag(ShieldAntiAdblockMethod?.some(method)) }
                } label: { Label("Anti-adblock method", systemImage: "theatermasks") }
            } header: { Text("Components") } footer: { Text("Default follows the wider setting (domain, website, then Settings).") }
            ShieldScopeRulesSection(model: model, scope: scope, privately: false)
            Section {
                Button { adding = ShieldRuleDraft(scopeIndex: 0, kind: .hide) } label: { Label("Add a Rule", systemImage: "plus.circle") }.frame(minHeight: 44)
                Button("Reset \(scope.kindTitle)", role: .destructive) { model.resetScope(scope, privately: false) }.frame(minHeight: 44)
            }
        }
        .appNavigationTitle(scope.title)
        .sheet(item: $adding) { draft in ShieldRuleEditor(model: model, scopes: [scope], draft: draft, privately: false) }
    }

    /// The method a scope chose, when it set any anti-adblock switch.
    private func methodChoice(_ settings: ShieldScopeSettings) -> ShieldAntiAdblockMethod? {
        guard settings.ads != nil || settings.antiAdblock != nil || settings.stealth != nil || settings.cloak != nil else { return nil }
        return ShieldAntiAdblockMethod(ShieldEffectiveSettings.resolve([(scope, settings)]))
    }
}
