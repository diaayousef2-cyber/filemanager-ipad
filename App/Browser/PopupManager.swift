import SwiftUI
import FileManagerCore

/// Explicit user rules for the first requested destination of a pop-up.
/// A redirect's eventual landing page is not substituted for the origin.
struct PopupManager: View {
    @ObservedObject var model: BrowserModel
    var globalOnly = false
    @State private var decision = PopupRule.Decision.block
    @State private var scope = Scope.website
    @State private var source = ""
    @State private var target = ""
    @State private var exactPath = true
    @State private var filter = ""
    @State private var error: String?
    @State private var initialized = false
    private enum Scope: String, CaseIterable, Identifiable {
        case global = "Global", website = "Website", domain = "Domain", page = "Page"
        var id: Self { self }
    }
    private var temporary: Bool { !globalOnly && model.incognito }
    private var rules: [PopupRule] {
        let list = temporary ? model.incognitoPopupRules.rules : model.preferences.shield.popupRules.rules
        return list.filter { (!globalOnly || $0.openerScope == nil) &&
            (filter.isEmpty || ($0.targetLabel + " " + $0.scopeLabel).localizedStandardContains(filter)) }
    }

    var body: some View {
        let visibleRules = rules
        Form {
            if let opened = model.popupOrigin(model.selectedTab), !globalOnly {
                Section("Opened Pop-up") {
                    LabeledContent("First address") { Text(opened.initial.absoluteString).lineLimit(4).textSelection(.enabled) }
                    if let final = model.currentPageURL, final != opened.initial {
                        LabeledContent("Current address") { Text(final.absoluteString).lineLimit(3).foregroundStyle(.secondary) }
                    }
                    Button("Use First Address", systemImage: "arrow.down.circle") { apply(origin: opened.source, initial: opened.initial) }
                }
            }
            Section("Add a Rule") {
                Picker("Action", selection: $decision) {
                    Text("Block").tag(PopupRule.Decision.block)
                    Text("Allow").tag(PopupRule.Decision.allow)
                }.pickerStyle(.segmented)
                TextField("Initial pop-up URL", text: $target).keyboardType(.URL).textContentType(.URL)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Toggle("Match exact path", isOn: $exactPath)
                if !globalOnly {
                    Picker("Apply on", selection: $scope) { ForEach(Scope.allCases) { Text($0.rawValue).tag($0) } }
                    if scope != .global {
                        TextField("Website opening it", text: $source).keyboardType(.URL).textContentType(.URL)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                    }
                }
                Button("Save Rule", systemImage: "checkmark.circle") { addRule() }
                    .disabled(target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if let error { Text(error).font(.caption).foregroundStyle(.red) }
                Text("Query parameters and fragments are ignored. Turn off exact path to match the whole destination domain.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if temporary {
                Section {
                    Label("Incognito rules are kept in memory and disappear when its session closes.", systemImage: "eye.slash")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            ForEach(PopupRule.Decision.allCases, id: \.self) { action in
                ruleSection(action, rules: visibleRules)
            }
        }
        .navigationTitle("Pop-up Manager")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $filter, prompt: "Find rules")
        .animation(Design.Motion.resolved(Design.Motion.quick), value: visibleRules)
        .onAppear {
            guard !initialized else { return }; initialized = true
            if globalOnly { scope = .global }
            else if let opened = model.popupOrigin(model.selectedTab) { apply(origin: opened.source, initial: opened.initial) }
            else {
                source = model.currentPageURL?.absoluteString ?? ""
                if let blocked = model.currentShieldTab?.blocked.first?.url, HTTPPolicy.allowed(blocked) { target = blocked.absoluteString }
            }
        }
    }

    private func ruleSection(_ action: PopupRule.Decision, rules: [PopupRule]) -> some View {
        Section(action == .block ? "Blocked" : "Allowed") {
            let matching = rules.filter { $0.decision == action }
            if matching.isEmpty { Text("No rules").foregroundStyle(.secondary) }
            ForEach(matching) { rule in
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: action == .block ? "hand.raised.fill" : "checkmark.shield.fill")
                        .foregroundStyle(action == .block ? Color.red : Color.green)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(rule.targetLabel).font(.subheadline.weight(.medium))
                        Text(rule.scopeLabel).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .swipeActions {
                    Button("Delete", systemImage: "trash", role: .destructive) { model.removePopupRule(rule.id, temporary: temporary) }
                }
                .swipeActions(edge: .leading, allowsFullSwipe: false) {
                    flipButton(rule)
                }
                .contextMenu {
                    flipButton(rule)
                    Button("Delete Rule", systemImage: "trash", role: .destructive) { model.removePopupRule(rule.id, temporary: temporary) }
                }
            }
        }
    }

    private func flipButton(_ rule: PopupRule) -> some View {
        let allow = rule.decision == .block
        return Button(allow ? "Allow Instead" : "Block Instead", systemImage: allow ? "checkmark.shield" : "hand.raised") {
            var updated = rule
            updated.decision = allow ? .allow : .block
            if !model.setPopupRule(updated, temporary: temporary) { error = model.error }
        }
        .tint(allow ? Color.green : Color.orange)
    }

    private func apply(origin: URL?, initial: URL) {
        source = origin?.absoluteString ?? ""; target = initial.absoluteString
        scope = origin == nil ? .global : .website; decision = .block
    }
    private func url(_ text: String) -> URL? {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = cleaned.contains("://") ? cleaned : "https://" + cleaned
        guard let url = URL(string: value), HTTPPolicy.allowed(url) else { return nil }
        return url
    }
    private func addRule() {
        guard let destination = url(target) else { error = "Enter a valid HTTP or HTTPS destination."; return }
        var opener: ShieldScope?
        if !globalOnly, scope != .global {
            guard let address = url(source), let scopes = ShieldScope.scopes(for: address, sites: model.shield.suffixes) else {
                error = "Enter the address of the website opening the pop-up."; return
            }
            let rank = scope == .website ? 0 : (scope == .domain ? 1 : 2)
            guard let match = scopes.first(where: { $0.rank == rank }) else { error = "This page cannot be named."; return }
            opener = match
        }
        guard let rule = PopupRule(decision: decision, openerScope: opener, destination: destination, matchPath: exactPath) else {
            error = "This address cannot be used as a rule."; return
        }
        guard model.setPopupRule(rule, temporary: temporary) else { error = model.error; return }
        error = nil; target = ""
    }
}
