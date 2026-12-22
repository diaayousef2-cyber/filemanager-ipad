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
    /// Names of other items in the affected folders, by folder (comparison keys).
    @State private var taken: [String: Set<String>] = [:]
    @State private var loaded = false

    private var inputs: [RenameInput] { items.map { RenameInput(name: $0.name, folder: $0.folder, parent: Self.parent($0)) } }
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
        let plan = RenamePlanner.plan(inputs, rule: rule, taken: taken)
        NavigationStack {
            Form {
                Section {
                    Picker("Rule", selection: $kind) { ForEach(Kind.allCases) { Text($0.rawValue).tag($0) } }
                        .pickerStyle(.segmented)
                    fields
                    Toggle("Keep extensions", isOn: $keepExtension)
                }
                Section {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        let problem = plan.problems[index]
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            HStack(spacing: 6) {
                                Image(systemName: problem == nil ? "arrow.turn.down.right" : "exclamationmark.triangle.fill")
                                    .font(.caption).foregroundStyle(problem == nil ? Color.secondary : Color.orange)
                                Text(plan.names[index]).foregroundStyle(problem == nil ? (plan.names[index] == item.name ? .secondary : .primary) : Color.orange).lineLimit(2)
                            }
                            if let problem { Text(problem.rawValue).font(.caption2).foregroundStyle(.orange) }
                        }
                        .accessibilityElement(children: .combine)
                    }
                } header: { Text("Preview") } footer: {
                    if !loaded { Text("Checking the folders…") }
                    else if plan.changed == 0 { Text("No name changes yet.") }
                    else if !plan.canApply { Text("Fix the marked names to continue.") }
                    else { Text(AppModel.count(plan.changed, "item") + " will be renamed. Undo reverses all of them at once.") }
                }
            }
            .appNavigationTitle("Rename " + AppModel.count(items.count, "Item"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Rename") {
                        let changes = items.indices.map { (entry: items[$0], name: plan.names[$0]) }
                        dismiss(); model.batchRename(changes)
                    }
                    .fontWeight(.semibold).disabled(!plan.canApply || !loaded).accessibilityIdentifier("batchRename.apply")
                }
            }
            .task { await loadTaken() }
        }
    }

    @ViewBuilder private var fields: some View {
        switch kind {
        case .replace:
            TextField("Find", text: $find).autocorrectionDisabled().textInputAutocapitalization(.never).accessibilityIdentifier("batchRename.find")
            TextField("Replace with", text: $replacement).autocorrectionDisabled().textInputAutocapitalization(.never).accessibilityIdentifier("batchRename.replace")
            Toggle("Regular expression", isOn: $regex)
            Toggle("Ignore case", isOn: $ignoreCase)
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

    static func parent(_ entry: ExplorerEntry) -> String {
        if let path = entry.publicPath { return "public:" + PublicStore.parent(of: path) }
        return "private:" + (entry.parentID?.uuidString ?? "")
    }
    /// Reads the names of the other items in every affected folder, once (names only).
    private func loadTaken() async {
        var renamedKeys: [String: Set<String>] = [:]
        for item in items { renamedKeys[Self.parent(item), default: []].insert(FileNaming.key(item.name)) }
        var result: [String: Set<String>] = [:]
        for item in items where result[Self.parent(item)] == nil {
            let key = Self.parent(item)
            var names = Set<String>()
            if let path = item.publicPath {
                names = Set(((try? await model.publicStore.names(in: PublicStore.parent(of: path))) ?? []).map(FileNaming.key))
            } else if item.vaultID != nil {
                names = (try? await model.vault.nameKeys(in: item.parentID)) ?? []
            }
            result[key] = names.subtracting(renamedKeys[key] ?? [])
        }
        taken = result; loaded = true
    }
}
