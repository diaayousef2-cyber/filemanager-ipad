import SwiftUI
import FileManagerCore

/// A rule being written in the editor.
struct ShieldRuleDraft: Identifiable {
    enum Kind: String, CaseIterable, Identifiable {
        case allow, block, hide, show, fix, disableFix
        var id: String { rawValue }
        var title: String {
            switch self {
            case .allow: "Allow Requests"
            case .block: "Block Requests"
            case .hide: "Hide Elements"
            case .show: "Show Elements"
            case .fix: "Add a Page Fix"
            case .disableFix: "Turn Off a Page Fix"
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
        PanelSheet("New Rule", size: .small, close: .cancel, unsaved: !draft.value.isEmpty,
                   confirm: PanelAction("Add", enabled: problem == nil && !draft.value.isEmpty, id: "shield.rule.add", action: save)) {
            CardForm(tint: Design.Topic.calm.color) {
                Section {
                    Picker(selection: $draft.kind) {
                        ForEach(ShieldRuleDraft.Kind.allCases) { kind in Label(kind.title, systemImage: kind.symbol).tag(kind) }
                    } label: { RowLabel("Rule", symbol: draft.kind.symbol) }
                    TextField(draft.kind.placeholder, text: $draft.value, axis: .vertical)
                        .font(.body.monospaced()).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .lineLimit(1...4).frame(minHeight: Design.Size.touch)
                        .accessibilityIdentifier("shield.rule.value")
                } header: { Text("Rule") } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(draft.kind.help)
                        if let problem { Text(problem).foregroundStyle(Design.warning) }
                        else if couldNotSave { Text("This rule could not be saved. Check the current session and its rule limit.").foregroundStyle(Design.warning) }
                    }
                }
                Section("Where") {
                    Picker("Applies To", selection: $draft.scopeIndex) {
                        ForEach(Array(scopes.enumerated()), id: \.offset) { offset, scope in Text(scope.kindTitle + " · " + scope.title).tag(offset) }
                        if let host = scopes.dropFirst().first?.host { Text("Pages under a path on " + host).tag(scopes.count) }
                    }
                    .pickerStyle(.inline).labelsHidden()
                    if draft.scopeIndex == scopes.count {
                        TextField("/videos/", text: $draft.customPath)
                            .font(.body.monospaced()).textInputAutocapitalization(.never).autocorrectionDisabled().frame(minHeight: Design.Size.touch)
                    }
                }
            }
            .environment(\.topicTint, Design.Topic.calm.color)
            .motion(Design.Motion.quick, value: draft.scopeIndex)
        }
        .onAppear { if profileAtOpen == nil { profileAtOpen = model.selectedSession } }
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
        if changed { Haptics.success(); dismiss() } else { Haptics.failure(); couldNotSave = true }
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
        CardList(tint: Design.Topic.calm.color) {
            ForEach(all, id: \.self) { scope in
                ShieldScopeRulesSection(model: model, scope: scope, privately: model.incognito)
            }
            Section {
                Button { adding = ShieldRuleDraft(scopeIndex: 0, kind: .hide) } label: { RowLabel("Add a Rule", symbol: "plus") }.accessibilityIdentifier("shield.rules.add")
            } footer: {
                Text("Rules use the website, domain or page you pick. Advanced filters in uBlock Origin syntax go in Browser Settings › Shields › My Filters.")
            }
        }
        .appNavigationTitle("Rules for This Site")
        .navigationBarTitleDisplayMode(.inline)
        .environment(\.topicTint, Design.Topic.calm.color)
        .sheet(item: $adding) { draft in ShieldRuleEditor(model: model, scopes: scopes, draft: draft) }
    }

    /// Saved page scopes on the same domain (other pages of the site).
    private func otherPages(host: String) -> [ShieldScope] {
        let keys = Set(model.preferences.shield.scopes.keys).union(model.incognito ? Set(model.incognitoScopes.keys) : [])
        return keys.filter { $0.hasPrefix(host + "/") }.compactMap(ShieldScope.init(key:)).sorted()
    }
}

extension Confirmation {
    /// Rules made by hand go with it.
    @MainActor static func resetting(_ scope: ShieldScope, _ model: BrowserModel, privately: Bool) -> Confirmation {
        Confirmation("Reset " + scope.title + "?", message: "Its switches and the rules you made for it are deleted.", action: "Reset " + scope.kindTitle) {
            Design.Motion.run { model.resetScope(scope, privately: privately) }
        }
    }
}

/// One scope's switches and rules, each removable.
struct ShieldScopeRulesSection: View {
    @ObservedObject var model: BrowserModel
    let scope: ShieldScope
    let privately: Bool
    @State private var question: Confirmation?

    var body: some View {
        let settings = model.scopeSettings(scope, privately: privately), owner = model.selectedSession
        let switches = ShieldEffectiveSettings.Switch.allCases.compactMap { field in settings.value(field).map { (field, $0) } }
        Section {
            if settings.isEmpty {
                Text("Nothing set — uses the wider settings.").font(.footnote).foregroundStyle(.secondary).frame(minHeight: 36)
            }
            ForEach(switches, id: \.0) { field, value in
                HStack {
                    RowLabel(field.title, symbol: field.symbol)
                    Spacer(minLength: 0)
                    FactChip(field == .popups ? (settings.popups == .block ? "Block All" : value ? "Smart" : "Allow") : value ? "On" : "Off", tint: value ? Design.success : Design.Topic.calm.color)
                }
                .swipeActions { SwipeRemove("Clear", symbol: "xmark") { model.setShieldSwitch(field, nil, scope: scope, privately: privately) } }
            }
            ForEach(ShieldRuleDraft.Kind.allCases) { kind in
                let writable = BrowserModel.editableRule(kind.keyPath, privately: privately)
                ForEach(settings[keyPath: kind.keyPath] ?? [], id: \.self) { value in
                    VStack(alignment: .leading, spacing: Design.Space.xs) {
                        FactChip(kind.title, symbol: kind.symbol, tint: kind == .allow || kind == .show ? Design.success : kind == .block || kind == .hide ? Design.danger : Design.Topic.tools.color)
                        Text(value).font(.footnote.monospaced()).lineLimit(3)
                        if !writable {
                            Label("Saved Rule · Read-only in Incognito", systemImage: "lock")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    .frame(minHeight: 44, alignment: .leading)
                    .swipeActions {
                        if writable {
                            SwipeRemove("Delete", symbol: "trash") {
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
                    Button("Reset", role: .destructive) { question = .resetting(scope, model, privately: privately) }.rowAction().textCase(nil).confirmation($question)
                }
            }
        }
    }
}
