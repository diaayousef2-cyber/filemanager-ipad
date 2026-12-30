import SwiftUI
import FileManagerCore

/// The rules of an album that fills itself: kinds, folder, name, age, order and size.
struct SmartRulesPanel: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    private let title: String, original: (name: String, rules: SmartRules)
    private let save: (String, SmartRules) -> Void
    @State private var name: String
    @State private var rules: SmartRules
    @State private var folderName: String?
    @State private var choosingFolder = false
    /// A folder was chosen that the rules of a private album cannot name.
    @State private var wrongFolder = false
    @State private var matches: Int?
    @State private var failed = false
    @State private var attempt = 0
    private struct LoadKey: Equatable { let session: UUID, attempt: Int }
    /// The library as the rules see it, read once per panel.
    @State private var library: Library?
    private struct Library { let session: UUID, files: [SmartCandidate], id = UUID() }
    private struct PreviewKey: Equatable { let library: UUID?, rules: SmartRules }

    init(title: String, name: String, rules: SmartRules, save: @escaping (String, SmartRules) -> Void) {
        self.title = title; original = (name, rules); self.save = save
        _name = State(initialValue: name); _rules = State(initialValue: rules)
    }
    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var valid: Bool { !trimmed.isEmpty && (try? rules.validate()) != nil }

    var body: some View {
        PanelSheet(title, close: .cancel, unsaved: name != original.name || rules != original.rules,
                   confirm: PanelAction(original.name.isEmpty ? "Create" : "Save", enabled: valid, id: "smart.save") { save(trimmed, rules); dismiss() }) {
            CardForm {
                Section { TextField("Album name", text: $name).accessibilityIdentifier("smart.name") } footer: { found }
                Section("Kinds") { KindChips(kinds: $rules.kinds) }
                Section {
                    Button { choosingFolder = true } label: { RowLabel("Folder", symbol: "folder", filled: false, value: rules.folder == nil ? "Whole Library" : folderName ?? "Chosen Folder") }
                    if rules.folder != nil {
                        SettingToggle("Include Subfolders", symbol: "folder.badge.plus", isOn: $rules.includeSubfolders)
                        Button("Whole Library") { rules.folder = nil }
                    }
                    TextField("Name contains", text: $rules.nameContains).autocorrectionDisabled()
                } header: { Text("Where") } footer: { if wrongFolder { Text("The Public folder can’t be used here. Choose a folder of the private library.").foregroundStyle(Design.warning) } }
                Section("Which and How Many") {
                    Picker(selection: $rules.modifiedWithinDays) {
                        Text("Any Time").tag(Int?.none); Text("Last 7 Days").tag(Int?.some(7)); Text("Last 30 Days").tag(Int?.some(30))
                        Text("Last 90 Days").tag(Int?.some(90)); Text("Last Year").tag(Int?.some(365))
                    } label: { RowLabel("Modified", symbol: "calendar", filled: false) }
                    Picker(selection: $rules.sort) { ForEach(SmartRules.Sort.allCases, id: \.self) { Text($0.title).tag($0) } } label: { RowLabel("Order", symbol: "arrow.up.arrow.down", filled: false) }
                    Picker(selection: $rules.limit) {
                        Text("No Limit").tag(Int?.none)
                        ForEach([25, 50, 100, 250, 500], id: \.self) { Text(Format.count($0, "item")).tag(Int?.some($0)) }
                    } label: { RowLabel("At Most", symbol: "number", filled: false) }
                }
            }
        }
        .sheet(isPresented: $choosingFolder) {
            DestinationPicker(request: DestinationRequest(items: [], mode: .choose) { target in
                switch target {
                case .publicFolder(let path): wrongFolder = model.inVault; if !wrongFolder { rules.folder = path.isEmpty ? nil : path }
                case .vaultFolder(let id): wrongFolder = false; rules.folder = id?.uuidString
                }
            }, model: model)
        }
        .task(id: rules.folder) {
            let key = rules.folder, session = model.presentationID
            folderName = nil
            let resolved = await model.smartFolderName(key)
            guard !Task.isCancelled, session == model.presentationID, key == rules.folder else { return }
            folderName = resolved
        }
        .task(id: LoadKey(session: model.presentationID, attempt: attempt)) {
            let session = model.presentationID
            library = nil; matches = nil; failed = false
            do {
                let entries = try await model.albumLibrary()
                let files = try await BackgroundWork.run {
                    try entries.enumerated().map { i, pair in
                        if i & 255 == 0 { try Task.checkCancellation() }
                        return pair.candidate
                    }
                }
                guard !Task.isCancelled, session == model.presentationID else { return }
                library = Library(session: session, files: files)
            } catch { if !Task.isCancelled, session == model.presentationID { failed = true } }
        }
        .task(id: PreviewKey(library: library?.id, rules: matching)) {
            guard let library, library.session == model.presentationID else { return }
            let rules = matching, files = library.files
            do {
                try await Task.sleep(for: .milliseconds(200))
                let count = try await BackgroundWork.run { try SmartPlaylistEngine.matchCount(rules, candidates: files, now: Date(), checkpoint: { try Task.checkCancellation() }) }
                guard !Task.isCancelled, library.session == model.presentationID, rules == matching else { return }
                matches = count
            } catch { if !Task.isCancelled, library.session == model.presentationID { failed = true } }
        }
    }
    /// The order decides which files stay within the limit, not how many there are.
    private var matching: SmartRules { var rules = rules; rules.sort = .name; return rules }
    @ViewBuilder private var found: some View {
        if failed {
            Button("Couldn’t Count the Files. Try Again", systemImage: "arrow.clockwise") { attempt += 1 }
                .accessibilityIdentifier("smart.preview.retry")
        } else {
            Label(matches.map { Format.count($0, "file") + ($0 == 1 ? " fits now" : " fit now") } ?? "Counting files…", systemImage: "sparkles")
                .contentTransition(.numericText()).motion(Design.Motion.quick, value: matches)
        }
    }
}

/// Which kinds count; none chosen means all of them.
private struct KindChips: View {
    @Binding var kinds: [String]
    private static let all = FileKind.allCases.filter { $0 != .folder }
    var body: some View {
        FlowLayout() {
            chip("All", symbol: "square.grid.2x2", chosen: kinds.isEmpty) { kinds = [] }
            ForEach(Self.all, id: \.self) { kind in
                chip(kind.title, symbol: kind.symbol, chosen: kinds.contains(kind.rawValue)) {
                    var next = Set(kinds)
                    if next.remove(kind.rawValue) == nil { next.insert(kind.rawValue) }
                    kinds = next.count == Self.all.count ? [] : next.sorted()
                }
            }
        }
        .padding(.vertical, Design.Space.xs)
    }
    private func chip(_ title: String, symbol: String, chosen: Bool, _ action: @escaping () -> Void) -> some View {
        Button { Haptics.select(); action() } label: { Chip(title: title, symbol: symbol, selected: chosen).padding(.vertical, 5).contentShape(Rectangle()) }
            .buttonStyle(.pressCard).accessibilityAddTraits(chosen ? [.isButton, .isSelected] : .isButton)
    }
}

extension AppModel {
    /// The name of a rule's folder: a path, or a private folder's identifier.
    func smartFolderName(_ key: String?) async -> String? {
        guard let key else { return nil }
        guard inVault else { return key.split(separator: "/").joined(separator: " › ") }
        guard let id = UUID(uuidString: key), let folder = try? await vault.item(id), inVault else { return nil }
        return folder.name
    }
}
