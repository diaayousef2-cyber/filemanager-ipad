import SwiftUI
import FileManagerCore

/// Rename many items at once with a live preview. Names that cannot be used are marked, and
/// Rename stays off until every name works. One step: all items are renamed or none, and one
/// Undo reverses them all.
struct BatchRenameSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let items: [ExplorerEntry]
    enum Kind: String, CaseIterable, Identifiable { case replace = "Replace", add = "Add Text", number = "Number", change = "Case", trim = "Clean Up"; var id: Self { self } }
    @State private var kind = Kind.replace
    @State private var find = ""
    @State private var replacement = ""
    @State private var regex = false
    @State private var ignoreCase = true
    @State private var addition = ""
    @State private var atEnd = true
    @State private var base = ""
    @State private var start = 1
    @State private var digits = 2
    @State private var placement = RenameRule.Placement.replace
    @State private var style = RenameRule.CaseStyle.title
    @State private var keepExtension = true
    /// Names of other items in the affected folders, by folder (comparison keys); nil while they are read.
    @State private var taken: [String: Set<String>]?
    @State private var folderError: String?
    @State private var attempt = 0
    @State private var plan: RenamePlan?
    /// The rule `plan` was made for: a newer one cannot be applied before its names are on screen.
    @State private var planned: RenameRule?

    private var rule: RenameRule {
        let operation: RenameRule.Operation
        switch kind {
        case .replace: operation = .replace(find: find, with: replacement, regex: regex, ignoreCase: ignoreCase)
        case .add: operation = .add(text: addition, atEnd: atEnd)
        case .number: operation = .number(text: base, start: start, digits: digits, placement: placement)
        case .change: operation = .changeCase(style)
        case .trim: operation = .trim
        }
        return RenameRule(operation, keepExtension: keepExtension)
    }

    var body: some View {
        let ready = plan?.canApply == true && planned == rule
        PanelSheet("Rename " + Format.count(items.count, "Item"), size: .large, close: .cancel, confirm: PanelAction("Rename", enabled: ready, id: "batchRename.apply", action: apply)) {
            CardForm {
                Section {
                    Picker("Rule", selection: $kind) { ForEach(Kind.allCases) { Text($0.rawValue).tag($0) } }
                        .pickerStyle(.segmented)
                    fields
                    SettingToggle("Keep Extensions", symbol: "doc.badge.ellipsis", isOn: $keepExtension)
                }
                .motion(value: kind)
                if let folderError {
                    Section {
                        Label(folderError, systemImage: "exclamationmark.triangle").foregroundStyle(Design.warning)
                        Button("Check Folders Again", systemImage: "arrow.clockwise") { attempt += 1 }
                    } header: { Text("Couldn’t Verify the Names") }
                }
                Section {
                    ForEach(items.indices, id: \.self) { row($0) }
                } header: { Text("Preview") } footer: { Text(summary) }
            }
        }
        .task(id: attempt) { await loadTaken() }
        .task(id: Request(rule: rule, ready: taken != nil)) { await replan() }
    }
    private struct Request: Equatable { let rule: RenameRule, ready: Bool }
    private func row(_ index: Int) -> some View {
        let item = items[index], name = plan?.names[index] ?? item.name, problem = plan?.problems[index]
        return VStack(alignment: .leading, spacing: Design.Space.xxs) {
            Text(item.name).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            HStack(spacing: Design.Space.s) {
                Image(systemName: problem == nil ? "arrow.turn.down.right" : "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(problem == nil ? Color.secondary : Design.warning).accessibilityHidden(true)
                Text(name).foregroundStyle(problem == nil ? (name == item.name ? .secondary : .primary) : Design.warning).lineLimit(2)
                    .contentTransition(.opacity)
            }
            if let problem { Text(problem.rawValue).font(.caption).foregroundStyle(Design.warning) }
        }
        .accessibilityElement(children: .combine)
    }
    private var summary: String {
        guard folderError == nil else { return "Names could not be verified. No files have been changed." }
        guard let plan else { return "Checking the folders…" }
        if plan.changed == 0, plan.problemCount == 0 { return "No name changes yet." }
        let wrong = plan.problemCount
        if wrong > 0 { return Format.count(wrong, "name") + " cannot be used. Fix " + (wrong == 1 ? "it" : "them") + " to continue." }
        return Format.count(plan.changed, "item") + " will be renamed. Undo reverses all of them at once."
    }
    private func apply() {
        guard let plan, plan.canApply, planned == rule else { return }
        let changes = items.indices.map { (entry: items[$0], name: plan.names[$0]) }
        dismiss(); model.batchRename(changes)
    }
    /// Thousands of names are worked out off the main actor, the newest rule only.
    private func replan() async {
        guard let taken else { return }
        let rule = rule, items = items
        if items.count > 500 { do { try await Task.sleep(for: .milliseconds(120)) } catch { return } }
        guard let made = try? await BackgroundWork.run({
            try RenamePlanner.plan(items.map { RenameInput(name: $0.name, folder: $0.folder, parent: Self.parent($0)) }, rule: rule, taken: taken) { try Task.checkCancellation() }
        }), !Task.isCancelled else { return }
        plan = made; planned = rule
    }

    @ViewBuilder private var fields: some View {
        switch kind {
        case .replace:
            TextField("Find", text: $find).autocorrectionDisabled().textInputAutocapitalization(.never).accessibilityIdentifier("batchRename.find")
            TextField("Replace with", text: $replacement).autocorrectionDisabled().textInputAutocapitalization(.never).accessibilityIdentifier("batchRename.replace")
            SettingToggle("Regular Expression", symbol: "asterisk", isOn: $regex)
            SettingToggle("Ignore Case", symbol: "textformat", isOn: $ignoreCase)
        case .add:
            TextField("Text", text: $addition).autocorrectionDisabled().accessibilityIdentifier("batchRename.text")
            Picker("Where", selection: $atEnd) { Text("Before Name").tag(false); Text("After Name").tag(true) }.pickerStyle(.segmented)
        case .number:
            TextField("Name (optional)", text: $base).autocorrectionDisabled().accessibilityIdentifier("batchRename.base")
            Picker("Where", selection: $placement) { ForEach(RenameRule.Placement.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
            Stepper("Start at \(start)", value: $start, in: 0...99_999)
            Stepper("Digits: \(digits)", value: $digits, in: 1...6)
        case .change:
            Picker("Case", selection: $style) { ForEach(RenameRule.CaseStyle.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
        case .trim:
            Text("Removes spaces and dots at the start and end, and repeated spaces inside names.").font(.subheadline).foregroundStyle(.secondary)
        }
    }

    nonisolated static func parent(_ entry: ExplorerEntry) -> String {
        if let path = entry.publicPath { return "public:" + PublicStore.parent(of: path) }
        return "private:" + (entry.parentID?.uuidString ?? "")
    }
    /// Reads the names of the other items in every affected folder, once (names only).
    private func loadTaken() async {
        let scope = ExplorerPresentationScope.current(model), rows = items
        folderError = nil; taken = nil; planned = nil
        do {
            let (renamed, folders) = try await BackgroundWork.run {
                var renamed: [String: Set<String>] = [:], folders: [String: ExplorerEntry] = [:]
                for (index, item) in rows.enumerated() {
                    if index & 255 == 0 { try Task.checkCancellation() }
                    let key = Self.parent(item)
                    renamed[key, default: []].insert(FileNaming.key(item.name))
                    if folders[key] == nil { folders[key] = item }
                }
                return (renamed, folders)
            }
            var result: [String: Set<String>] = [:]
            for (key, item) in folders {
                try Task.checkCancellation()
                let selected = renamed[key] ?? []
                if let path = item.publicPath {
                    let names = try await model.publicStore.names(in: PublicStore.parent(of: path), includingHidden: true)
                    result[key] = try await BackgroundWork.run {
                        var others = Set<String>()
                        for (index, name) in names.enumerated() {
                            if index & 255 == 0 { try Task.checkCancellation() }
                            let nameKey = FileNaming.key(name)
                            if !selected.contains(nameKey) { others.insert(nameKey) }
                        }
                        return others
                    }
                } else if item.vaultID != nil {
                    let names = try await model.vault.nameKeys(in: item.parentID)
                    result[key] = try await BackgroundWork.run { names.subtracting(selected) }
                } else { throw FMError.invalidPath }
            }
            guard !Task.isCancelled, scope == .current(model) else { return }
            taken = result
        } catch is CancellationError {} catch {
            if !Task.isCancelled, scope == .current(model) { folderError = FileJob.message(error) }
        }
    }
}
