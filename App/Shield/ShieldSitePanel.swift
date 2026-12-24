import SwiftUI
import FileManagerCore

/// The address-bar button: a shield with the number of things stopped on this page.
struct ShieldButtonLabel: View {
    @ObservedObject var model: BrowserModel
    let tab: UUID
    var body: some View {
        let effective = model.shieldEffective(tab: tab), up = effective.shields
        let blocked = model.page(tab).shieldStats?.total ?? 0
        let relaxed = up && ShieldEffectiveSettings.Switch.components.contains { $0 != .removeWall && !effective.value($0) }
        IconLabel(symbol: up ? (relaxed ? "shield.righthalf.filled" : "shield.lefthalf.filled") : "shield.slash", badge: up ? blocked : 0, tint: up ? Design.accent : .secondary)
            .help("Shields and Site Controls")
            .accessibilityLabel("Shields and site controls")
            .accessibilityValue(up ? "\(blocked) blocked on this page" + (relaxed ? ", some shields relaxed" : "") : "Shields off for this site")
    }
}

/// A shield with the count of what it stopped. Up, rings go out from it and it stands in color; down, it is gray and still.
struct ShieldFigure: View {
    let up: Bool
    let count: Int
    @ScaledMetric(relativeTo: .title) private var side: CGFloat = 84
    var body: some View {
        let tint = up ? Design.Topic.security.color : Design.Topic.calm.color
        ZStack {
            Ripples(active: up, tint: tint).frame(width: side * 1.8, height: side * 1.5)
            Image(systemName: up ? "shield.fill" : "shield.slash").font(.system(size: side, weight: .regular))
                .contentTransition(.symbolEffect(.replace))
                .foregroundStyle(LinearGradient(colors: [tint.mix(with: .white, by: 0.2), tint.mix(with: .black, by: 0.12)], startPoint: .top, endPoint: .bottom))
                .symbolEffect(.bounce, value: up)
                .elevation(up ? .floating : .flat)
            if up {
                Text(count.formatted(.number.notation(.compactName))).font(.system(size: side * 0.27, weight: .bold, design: .rounded)).monospacedDigit()
                    .contentTransition(.numericText(value: Double(count))).foregroundStyle(.white).lineLimit(1).minimumScaleFactor(0.5)
                    .frame(width: side * 0.7).offset(y: -side * 0.04).arrives(scale: 0.5)
            }
        }
        .motion(Design.Motion.pop, value: up)
        .motion(Design.Motion.quick, value: count)
        .accessibilityHidden(true)
    }
}

/// Shield controls for the current page, at the top of the site panel: the master switch for the website,
/// a scope picker (website, domain, page) and every shield component, plus the page inspectors.
struct ShieldSiteSection: View {
    @ObservedObject private var model: BrowserModel
    /// Tells when a change has been compiled; the browser itself does not say so.
    @ObservedObject private var shield: BrowserShield
    private let close: () -> Void
    @State private var scopeIndex = 0
    private static let tint = Design.Topic.security.color

    init(model: BrowserModel, close: @escaping () -> Void) { self.model = model; shield = model.shield; self.close = close }

    var body: some View {
        let scopes = model.currentShieldScopes, effective = model.currentShieldEffective
        if let site = scopes.first {
            master(site, effective: effective)
            if effective.shields {
                components(scopes, effective: effective)
                inspectors(scopes)
                popups
            }
        }
    }

    // MARK: Up or down

    private func master(_ site: ShieldScope, effective: ShieldEffectiveSettings) -> some View {
        let up = effective.shields, stats = model.currentShieldStats
        return Section {
            VStack(spacing: Design.Space.m) {
                ShieldFigure(up: up, count: stats.total)
                Toggle(isOn: Binding(get: { up }, set: { value in Haptics.tap(); Design.Motion.run { model.setShieldsUp(value, scope: effective.origins[.shields] ?? site) } })) {
                    VStack(alignment: .leading, spacing: Design.Space.xxs) {
                        Text(up ? "Shields are up" : "Shields are down").font(.headline).contentTransition(.opacity)
                        Text(summary(effective, site: site.title)).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityIdentifier("shield.toggle")
                if up { ShieldStatsGrid(stats: stats) }
            }
            .padding(Design.Space.l)
            .cardSurface(tint: up ? Self.tint : nil)
            .shimmer(shield.applying)
            .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
        } header: {
            Text(site.title).textCase(nil)
        } footer: {
            VStack(alignment: .leading, spacing: Design.Space.xs) {
                if shield.applying { Label("Applying your changes… open pages reload when they are ready.", systemImage: "hourglass") }
                if model.incognito { Text("Incognito: changes here last until the private session closes.") }
            }
        }
    }

    /// What is actually stopped on the page, in one sentence.
    private func summary(_ effective: ShieldEffectiveSettings, site: String) -> String {
        guard effective.shields else { return "Nothing is blocked on \(site)." }
        let off = ShieldEffectiveSettings.Switch.components.filter { $0 != .removeWall && !effective.value($0) }
        let method = ShieldAntiAdblockMethod(effective)
        let anti = method == .standard ? "" : " Anti-adblock: " + method.title + "."
        if off.isEmpty { return "Ads, trackers, pop-ups and redirects are blocked on \(site)." + anti }
        return "Relaxed: " + off.map { $0.title.lowercased() }.joined(separator: ", ") + " off." + anti
    }

    // MARK: Components

    private func components(_ scopes: [ShieldScope], effective: ShieldEffectiveSettings) -> some View {
        let scope = scopes[min(scopeIndex, scopes.count - 1)], privately = model.incognito
        return Section {
            Picker("Apply changes to", selection: $scopeIndex) {
                ForEach(Array(scopes.enumerated()), id: \.offset) { offset, value in Text(value.kindTitle).tag(offset) }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("shield.scope")
            ForEach(ShieldEffectiveSettings.Switch.components, id: \.self) { field in
                ShieldSwitchRow(model: model, field: field, scope: scope, effective: effective, privately: privately)
            }
            ShieldMethodRow(model: model, scope: scope, effective: effective)
            if let site = scopes.first?.key, let learned = model.learnedShield(site, privately: privately) { learnedRow(learned, site: site) }
        } header: {
            Text("Shields for " + scope.title).textCase(nil)
        } footer: {
            Text("Changes apply to the \(scope.kindTitle.lowercased()) you pick and are remembered. A page setting beats its domain, and a domain setting beats its website.")
        }
        .environment(\.topicTint, Self.tint)
    }

    /// What the shield found out about the website by itself.
    private func learnedRow(_ learned: ShieldLearned, site: String) -> some View {
        let found = [learned.method.map { "Method: " + $0.title }, learned.removeWall == true ? "walls are removed" : nil].compactMap { $0 }.joined(separator: ", ")
        return HStack {
            RowLabel("Anti-adblock: found automatically", detail: found.isEmpty ? nil : found, symbol: "wand.and.sparkles", tint: Design.success)
            Spacer(minLength: Design.Space.s)
            Button("Forget") { Haptics.select(); Design.Motion.run { model.forgetLearnedShield(site) } }.rowAction().accessibilityIdentifier("shield.learned.forget")
        }
        .accessibilityIdentifier("shield.learned")
    }

    // MARK: This page

    private func inspectors(_ scopes: [ShieldScope]) -> some View {
        Section {
            NavigationLink { ShieldRequestsView(model: model, scopes: scopes) } label: { RowLabel("Blocked on This Page", symbol: "network.slash", value: model.currentShieldTab?.requests.addresses.count.formatted() ?? "0") }
                .accessibilityIdentifier("shield.requests")
            NavigationLink { ShieldHiddenInspector(model: model, scopes: scopes) } label: { RowLabel("Hidden on This Page", symbol: "eye.slash.fill") }
                .accessibilityIdentifier("shield.hiddenInspector")
            NavigationLink { ShieldFixesView(model: model, scopes: scopes) } label: { RowLabel("Page Fixes", symbol: "wrench.and.screwdriver.fill", value: model.currentPageFixes.count.formatted()) }
                .accessibilityIdentifier("shield.fixes")
            NavigationLink { ShieldScopeRulesView(model: model, scopes: scopes) } label: { RowLabel("Rules for This Site", symbol: "list.bullet.rectangle.fill") }
                .accessibilityIdentifier("shield.rules")
            Button { close(); model.startZapper() } label: { RowLabel("Hide Elements on This Page", symbol: "hand.tap.fill") }
                .accessibilityIdentifier("shield.hideElements")
                .disabled(model.currentPageURL == nil)
        } header: { Text("This Page") }
        .environment(\.topicTint, Self.tint)
    }

    @ViewBuilder private var popups: some View {
        if let blocked = model.currentShieldTab?.blocked, !blocked.isEmpty {
            Section("Blocked Pop-ups") {
                ForEach(blocked.prefix(5)) { popup in
                    HStack(spacing: Design.Space.m) {
                        RowLabel(popup.url?.host ?? "Blank window", detail: popup.reason.title, symbol: "macwindow.badge.plus", tint: Design.warning)
                        Spacer(minLength: Design.Space.s)
                        if popup.url != nil { Button("Open") { close(); model.openBlockedPopup(popup) }.rowAction() }
                    }
                }
            }
        }
    }
}

/// One shield component for the page: shows the value in force and where it comes from; changing it saves
/// it on the chosen scope. A value set on a more specific scope is pointed out, with a way to clear it.
private struct ShieldSwitchRow: View {
    @ObservedObject var model: BrowserModel
    let field: ShieldEffectiveSettings.Switch
    let scope: ShieldScope
    let effective: ShieldEffectiveSettings
    let privately: Bool

    var body: some View {
        let origin = effective.origins[field], on = effective.value(field)
        let local = model.scopeSettings(scope, privately: privately).value(field)
        let overridden = origin.map { $0.rank > scope.rank || ($0.rank == scope.rank && $0 != scope) } ?? false
        VStack(alignment: .leading, spacing: Design.Space.xs) {
            if field == .popups {
                Picker(selection: Binding(get: { effective.popups }, set: { model.setPopups($0, scope: scope) })) {
                    Text("Smart").tag(ShieldSitePopups.automatic)
                    Text("Allow").tag(ShieldSitePopups.allow)
                    Text("Block All").tag(ShieldSitePopups.block)
                } label: { label(on) }
                .accessibilityIdentifier("shield.popups")
            } else {
                Toggle(isOn: Binding(get: { on }, set: { model.setShieldSwitch(field, $0, scope: scope) })) { label(on) }
                    .accessibilityIdentifier("shield.switch." + field.rawValue)
            }
            ShieldOriginNote(origin: origin, scope: scope, wins: overridden)
        }
        .motion(Design.Motion.quick, value: on)
        .contextMenu {
            if local != nil { Button("Use \(scope.kindTitle == "Website" ? "Default" : "Wider Setting")", systemImage: "arrow.uturn.backward") { model.setShieldSwitch(field, nil, scope: scope) } }
            if overridden, let origin { Button("Clear \(origin.kindTitle) Setting", systemImage: "xmark.circle") { model.setShieldSwitch(field, nil, scope: origin) } }
        }
    }
    private func label(_ on: Bool) -> some View { RowLabel(field.title, detail: field.detail, symbol: field.symbol, tint: on ? nil : Design.Topic.calm.color) }
}

/// Where the value in force comes from, as a chip under the row.
private struct ShieldOriginNote: View {
    let origin: ShieldScope?
    let scope: ShieldScope
    /// A more specific place beats what is changed here.
    let wins: Bool
    var body: some View {
        if let origin {
            let text = wins ? "Set on \(origin.kindTitle.lowercased()) \(origin.title), which wins here" : origin == scope ? "Set for this \(scope.kindTitle.lowercased())" : "From \(origin.kindTitle.lowercased()) \(origin.title)"
            FactChip(text, symbol: wins ? "exclamationmark.triangle" : origin.symbol, tint: wins ? Design.warning : Design.Topic.calm.color).padding(.leading, 44)
        }
    }
}

/// How the page defeats ad-blocker detection: one method, chosen for the picked scope, or being tried.
private struct ShieldMethodRow: View {
    @ObservedObject var model: BrowserModel
    let scope: ShieldScope
    let effective: ShieldEffectiveSettings

    var body: some View {
        let method = ShieldAntiAdblockMethod(effective)
        let site = model.currentShieldScopes.first?.key ?? ""
        let trying = model.antiAdblockTrial[site]
        let origin = model.antiAdblockOrigin(effective)
        VStack(alignment: .leading, spacing: Design.Space.xs) {
            Picker(selection: Binding(get: { trying ?? method }, set: { model.setAntiAdblockMethod($0, scope: scope) })) {
                ForEach(ShieldAntiAdblockMethod.allCases, id: \.self) { value in Text(value.title).tag(value) }
            } label: { RowLabel("Anti-adblock method", detail: (trying ?? method).detail, symbol: (trying ?? method).symbol) }
            .accessibilityIdentifier("shield.method")
            if trying != nil { FactChip("Being tried. Pick it to keep it.", symbol: "flask", tint: Design.warning).padding(.leading, 44) }
            else { ShieldOriginNote(origin: origin, scope: scope, wins: (origin?.rank ?? 0) > scope.rank) }
        }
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
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: Design.Space.s)], spacing: Design.Space.s) {
            ForEach(items, id: \.0) { title, symbol, value in
                HStack(spacing: Design.Space.s) {
                    Image(systemName: symbol).font(.footnote.weight(.semibold)).foregroundStyle(value > 0 ? Design.Topic.security.color : .secondary).frame(width: 18)
                    VStack(alignment: .leading, spacing: 0) {
                        RollingText(value).font(.headline).foregroundStyle(value > 0 ? Color.primary : Color.secondary)
                        Text(title).font(.caption2).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
                    }
                    Spacer(minLength: 0)
                }
                .padding(Design.Space.s)
                .background(Design.inset.opacity(0.8), in: .rounded(Design.Radius.control))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(title): \(value)")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("shield.stats")
    }
}

extension ShieldScope {
    var symbol: String { switch self { case .site: "globe"; case .host: "server.rack"; case .page: "doc.text" } }
}
