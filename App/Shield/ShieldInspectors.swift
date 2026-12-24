import SwiftUI
import FileManagerCore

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
                Button(role: role) { action(scope) } label: { Label("On This " + scope.kindTitle, systemImage: scope.symbol) }
            }
        } label: { Label(title, systemImage: systemImage) }
    }
}

/// Said while a change compiles, with light passing over it.
struct ShieldApplying: View {
    var body: some View {
        Section { NoticeBanner("Applying your changes…", detail: "The page reloads when they are ready.", symbol: "hourglass").shimmer(radius: Design.Radius.tile) }
            .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
    }
}

/// Requests the lists blocked on this page, grouped by host, each with allow actions per scope.
struct ShieldRequestsView: View {
    @ObservedObject private var model: BrowserModel
    @ObservedObject private var shield: BrowserShield
    private let scopes: [ShieldScope]

    init(model: BrowserModel, scopes: [ShieldScope]) { self.model = model; shield = model.shield; self.scopes = scopes }

    var body: some View {
        let log = model.currentShieldTab?.requests ?? ShieldRequestLog()
        let groups = log.byHost
        CardList(tint: Design.Topic.security.color) {
            if model.incognito {
                Section { NoticeBanner("Allowing needs a regular session", detail: "It saves a rule. You can still relax request blocking for this page.") }.listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
            }
            if shield.applying { ShieldApplying() }
            ForEach(groups, id: \.host) { group in
                Section {
                    ForEach(group.addresses.prefix(30), id: \.self) { address in
                        let count = log.counts[address] ?? 1
                        HStack(alignment: .firstTextBaseline) {
                            Text(path(address)).font(.footnote.monospaced()).lineLimit(2).truncationMode(.middle)
                            Spacer(minLength: 6)
                            if count > 1 { FactChip("×\(count)", tint: Design.Topic.calm.color, value: Double(count)) }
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
                    HStack(spacing: Design.Space.s) {
                        Text(group.host).textCase(nil).font(.subheadline.weight(.semibold)).foregroundStyle(.primary).lineLimit(1).truncationMode(.middle)
                        FactChip(group.count.formatted() + " blocked", tint: Design.danger, value: Double(group.count)).textCase(nil)
                        Spacer(minLength: 0)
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
                EmptyState("Nothing blocked yet", symbol: "network", message: "Requests the filter lists block on this page appear here. Reload the page to see all of them.", tint: Design.Topic.security.color)
            }
        }
        .appNavigationTitle("Blocked on This Page")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func path(_ address: String) -> String {
        guard let url = URL(string: address) else { return address }
        let path = url.path.isEmpty ? "/" : url.path
        return path + (url.query.map { "?" + $0 } ?? "")
    }
}

/// Elements hidden on this page (by lists or by the person), with show and hide actions per scope.
struct ShieldHiddenInspector: View {
    @ObservedObject private var model: BrowserModel
    @ObservedObject private var shield: BrowserShield
    private let scopes: [ShieldScope]
    @State private var items: [ShieldHiddenItem]?
    @State private var filter = ""

    init(model: BrowserModel, scopes: [ShieldScope]) { self.model = model; shield = model.shield; self.scopes = scopes }

    var body: some View {
        CardList(tint: Design.Topic.security.color) {
            if shield.applying { ShieldApplying() }
            if let items {
                let visible = filter.isEmpty ? items : items.filter { $0.selector.localizedCaseInsensitiveContains(filter) }
                ForEach(visible) { item in row(item) }
            }
        }
        .overlay {
            if items == nil { LoadingState("Looking at this page…") }
            else if items?.isEmpty == true {
                EmptyState("Nothing hidden", symbol: "eye", message: "No element on this page is hidden by a filter or by you.", tint: Design.Topic.security.color)
            }
        }
        .searchable(text: $filter, prompt: "Filter selectors")
        .appNavigationTitle("Hidden on This Page")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: shield.applying) { if !shield.applying { items = await model.inspectHiddenElements() } }
        .refreshable { items = await model.inspectHiddenElements() }
    }

    private func row(_ item: ShieldHiddenItem) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(item.selector).font(.footnote.monospaced()).lineLimit(3)
                FactChip(item.shown ? "Shown by you" : item.origin.rawValue, symbol: item.shown ? "eye" : "eye.slash", tint: item.shown ? Design.success : item.origin == .yours ? Design.accent : Design.Topic.calm.color)
            }
            Spacer(minLength: 6)
            if item.count > 0 { RollingText(item.count).font(.caption.weight(.semibold)).foregroundStyle(.secondary) }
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
        CardList(tint: Design.Topic.security.color) {
            Section {
                ForEach(fixes.indices, id: \.self) { index in
                    let fix = fixes[index]
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(fix.call.text).font(.footnote.monospaced()).lineLimit(3)
                            FactChip(fix.yours ? "Your fix" : (fix.disabled ? "Off here" : "From filter lists"), tint: fix.disabled ? Design.warning : fix.yours ? Design.accent : Design.Topic.calm.color)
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
                Button { adding = ShieldRuleDraft(scopeIndex: 0, kind: .fix) } label: { RowLabel("Add a Page Fix", symbol: "plus") }
            }
        }
        .overlay { if fixes.isEmpty { EmptyState("No page fixes here", symbol: "wrench.and.screwdriver", tint: Design.Topic.security.color).allowsHitTesting(false) } }
        .appNavigationTitle("Page Fixes")
        .navigationBarTitleDisplayMode(.inline)
        .environment(\.topicTint, Design.Topic.security.color)
        .sheet(item: $adding) { draft in ShieldRuleEditor(model: model, scopes: scopes, draft: draft) }
    }
}
