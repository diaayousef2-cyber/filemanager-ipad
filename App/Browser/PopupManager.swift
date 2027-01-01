import SwiftUI
import FileManagerCore

/// Explicit user rules for the first requested destination of a pop-up.
/// A redirect's eventual landing page is not substituted for the origin.
struct PopupManager: View {
    @ObservedObject var model: BrowserModel
    var globalOnly = false
    /// Off inside a panel that has the title already.
    var titled = true
    var body: some View {
        // Never re-use a draft or its captured address after switching windows/profiles/tabs.
        // Redirects within one tab deliberately keep its initially requested address.
        PopupRuleEditor(model: model, globalOnly: globalOnly, titled: titled)
            .id(Context(window: model.tabDragToken, profile: model.selectedSession, tab: globalOnly ? nil : model.selectedTab))
    }

    private struct Context: Hashable { let window: UUID, profile: UUID; let tab: UUID? }

    static func draftAddresses(opened: (source: URL?, initial: URL)?, blocked: [ShieldBlockedPopup], current: URL?) -> (source: URL?, target: URL?) {
        if let opened { return (opened.source, opened.initial) }
        for record in blocked {
            if let url = record.url, HTTPPolicy.allowed(url) { return (record.source, url) }
        }
        return (current, nil)
    }
}

private struct PopupRuleEditor: View {
    @ObservedObject var model: BrowserModel
    let globalOnly: Bool
    let titled: Bool
    private static let tint = BrowserSettingsPage.popups.tint
    @State private var decision = PopupRule.Decision.block
    @State private var scope = Scope.website
    @State private var source = ""
    @State private var target = ""
    @State private var exactPath = true
    @State private var filter = ""
    @State private var error: String?
    @State private var initialized = false
    @State private var refused = 0
    private enum URLField: Hashable { case source, target }
    @FocusState private var focusedURL: URLField?
    private enum Scope: String, CaseIterable, Identifiable {
        case website = "Website", domain = "Domain", page = "Page"
        var id: Self { self }
    }
    private var temporary: Bool { !globalOnly && model.incognito }
    private var rules: [PopupRule] {
        let list = temporary ? model.incognitoPopupRules.rules : model.preferences.shield.popupRules.rules
        return list.filter { (($0.openerScope == nil) == globalOnly) &&
            (filter.isEmpty || ($0.targetLabel + " " + $0.scopeLabel).localizedStandardContains(filter)) }
    }

    var body: some View {
        let visibleRules = rules
        Group {
            if titled { form(visibleRules).appNavigationTitle(globalOnly ? "Global Pop-up Rules" : "Website Pop-up Rules").navigationBarTitleDisplayMode(.inline) }
            else { form(visibleRules) }
        }
        .searchable(text: $filter, prompt: "Find rules").searchBeforeDone()
        .motion(value: visibleRules)
        .onAppear(perform: fill)
    }

    private func form(_ visibleRules: [PopupRule]) -> some View {
        CardForm(tint: Self.tint) {
            if let opened = model.popupOrigin(model.selectedTab), !globalOnly { openedSection(opened.source, opened.initial) }
            editor
            if temporary {
                Section { NoticeBanner("Only while Incognito is open", detail: "Incognito windows share these rules. Closing the last Incognito session removes them.", symbol: "eye.slash.fill") }
                    .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
            }
            ForEach(PopupRule.Decision.allCases, id: \.self) { action in ruleSection(action, rules: visibleRules) }
        }
        .environment(\.topicTint, Self.tint)
    }

    private func openedSection(_ origin: URL?, _ initial: URL) -> some View {
        Section("Opened Pop-up") {
            LabeledContent("First Address") { Text(initial.absoluteString).lineLimit(4).textSelection(.enabled) }
            if let final = model.currentPageURL, final != initial {
                LabeledContent("Current Address") { Text(final.absoluteString).lineLimit(3).foregroundStyle(.secondary) }
            }
            Button { apply(origin: origin, initial: initial) } label: { RowLabel("Use First Address", symbol: "arrow.down.circle") }
        }
    }

    private var editor: some View {
        Section {
            FilterPills(options: [.init(value: PopupRule.Decision.block, title: "Block", symbol: "hand.raised.fill"), .init(value: .allow, title: "Allow", symbol: "checkmark.shield.fill")], selection: $decision)
            urlRow("Initial pop-up URL", text: $target, field: .target)
            SettingToggle("Match Exact Path", symbol: "scope", isOn: $exactPath)
            if !globalOnly {
                Picker(selection: $scope) { ForEach(Scope.allCases) { Text($0.rawValue).tag($0) } } label: { RowLabel("Apply On", symbol: "globe") }
                urlRow("Website opening it", text: $source, field: .source)
            }
            Button("Save Rule", systemImage: "checkmark.circle", action: addRule).rowAction(prominent: true).shake(refused)
                .disabled(target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if let error { Label(error, systemImage: "exclamationmark.circle").font(.footnote).foregroundStyle(Design.danger) }
        } header: { Text("Add a Rule") } footer: { Text("Query parameters and fragments are ignored. Turn off exact path to match the whole destination domain.") }
    }

    /// Keep native text selection and editing, while the surrounding white row
    /// also focuses its field. The hit region belongs behind, not over, the text.
    private func urlRow(_ title: String, text: Binding<String>, field: URLField) -> some View {
        TextField(title, text: text)
            .keyboardType(.URL).textContentType(.URL)
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            .focused($focusedURL, equals: field)
            .frame(maxWidth: .infinity, minHeight: Design.Size.touch, alignment: .leading)
            .padding(Design.Space.l)
            .background {
                Color.clear.contentShape(Rectangle())
                    .onTapGesture { focusedURL = field }
                    .accessibilityHidden(true)
            }
            .listRowInsets(EdgeInsets())
    }

    private func fill() {
        guard !initialized else { return }; initialized = true
        guard !globalOnly else { return }
        let draft = PopupManager.draftAddresses(opened: model.popupOrigin(model.selectedTab), blocked: model.currentShieldTab?.blocked ?? [], current: model.currentPageURL)
        source = draft.source?.absoluteString ?? ""; target = draft.target?.absoluteString ?? ""
    }

    private func ruleSection(_ action: PopupRule.Decision, rules: [PopupRule]) -> some View {
        let matching = rules.filter { $0.decision == action }
        return Section {
            if matching.isEmpty { Text("No rules").foregroundStyle(.secondary) }
            ForEach(matching) { rule in
                RowLabel(rule.targetLabel, detail: rule.scopeLabel, symbol: action == .block ? "hand.raised.fill" : "checkmark.shield.fill", tint: action == .block ? Design.danger : Design.success)
                .swipeActions {
                    SwipeRemove("Delete", symbol: "trash") { model.removePopupRule(rule.id, temporary: temporary) }
                }
                .swipeActions(edge: .leading, allowsFullSwipe: false) {
                    flipButton(rule)
                }
                .contextMenu {
                    flipButton(rule)
                    Button("Delete Rule", systemImage: "trash", role: .destructive) { model.removePopupRule(rule.id, temporary: temporary) }
                }
            }
        } header: {
            HStack(spacing: Design.Space.s) { StatusDot(tint: action == .block ? Design.danger : Design.success); Text(action == .block ? "Blocked" : "Allowed"); RollingText(matching.count).foregroundStyle(.tertiary) }
        }
    }

    private func flipButton(_ rule: PopupRule) -> some View {
        let allow = rule.decision == .block
        return Button(allow ? "Allow Instead" : "Block Instead", systemImage: allow ? "checkmark.shield" : "hand.raised") {
            var updated = rule
            updated.decision = allow ? .allow : .block
            if !model.setPopupRule(updated, temporary: temporary) { error = model.error }
        }
        .tint(allow ? Design.success : Design.warning)
    }

    private func apply(origin: URL?, initial: URL) {
        source = origin?.absoluteString ?? ""; target = initial.absoluteString
        scope = .website; decision = .block
    }
    private func url(_ text: String) -> URL? {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = cleaned.contains("://") ? cleaned : "https://" + cleaned
        guard let url = URL(string: value), HTTPPolicy.allowed(url) else { return nil }
        return url
    }
    private func addRule() {
        if let problem = save() { error = problem; refused += 1; Haptics.failure() } else { error = nil; target = ""; Haptics.success() }
    }
    /// What stands against the rule, or nil when it was saved.
    private func save() -> String? {
        guard let destination = url(target) else { return "Enter a valid HTTP or HTTPS destination." }
        var opener: ShieldScope?
        if !globalOnly {
            guard let address = url(source), let scopes = ShieldScope.scopes(for: address, sites: model.shield.suffixes) else { return "Enter the address of the website opening the pop-up." }
            let rank = scope == .website ? 0 : (scope == .domain ? 1 : 2)
            guard let match = scopes.first(where: { $0.rank == rank }) else { return "This page cannot be named." }
            opener = match
        }
        guard let rule = PopupRule(decision: decision, openerScope: opener, destination: destination, matchPath: exactPath) else { return "This address cannot be used as a rule." }
        return model.setPopupRule(rule, temporary: temporary) ? nil : model.error ?? "The rule could not be saved."
    }
}
