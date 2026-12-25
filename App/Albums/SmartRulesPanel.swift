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
                    Picker("Modified", selection: $rules.modifiedWithinDays) {
                        Text("Any time").tag(Int?.none); Text("Last 7 days").tag(Int?.some(7)); Text("Last 30 days").tag(Int?.some(30))
                        Text("Last 90 days").tag(Int?.some(90)); Text("Last year").tag(Int?.some(365))
                    }
                    Picker("Order", selection: $rules.sort) { ForEach(SmartRules.Sort.allCases, id: \.self) { Text($0.title).tag($0) } }
                    Picker("At most", selection: $rules.limit) {
                        Text("No limit").tag(Int?.none)
                        ForEach([25, 50, 100, 250, 500], id: \.self) { Text(Format.count($0, "item")).tag(Int?.some($0)) }
                    }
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
        .task(id: rules.folder) { folderName = await model.smartFolderName(rules.folder) }
        .task(id: model.presentationID) {
            let session = model.presentationID
            library = nil; matches = nil
            guard let files = try? await model.albumLibrary(), !Task.isCancelled, session == model.presentationID else { return }
            library = Library(session: session, files: files.map(\.candidate))
        }
        .task(id: PreviewKey(library: library?.id, rules: matching)) {
            guard let library, library.session == model.presentationID else { return }
            let rules = matching, files = library.files
            do {
                try await Task.sleep(for: .milliseconds(200))
                matches = try await BackgroundWork.run { try SmartPlaylistEngine.matchCount(rules, candidates: files, now: Date(), checkpoint: { try Task.checkCancellation() }) }
            } catch { /* A newer change took over. */ }
        }
    }
    /// The order decides which files stay within the limit, not how many there are.
    private var matching: SmartRules { var rules = rules; rules.sort = .name; return rules }
    private var found: some View {
        Label(matches.map { Format.count($0, "file") + ($0 == 1 ? " fits now" : " fit now") } ?? "Counting files…", systemImage: "sparkles")
            .contentTransition(.numericText()).motion(Design.Motion.quick, value: matches)
    }
}

/// Which kinds count; none chosen means all of them.
private struct KindChips: View {
    @Binding var kinds: [String]
    private static let all = FileKind.allCases.filter { $0 != .folder }
    var body: some View {
        FlowRow(spacing: Design.Space.s) {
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

/// Pieces side by side, on as many lines as they need.
struct FlowRow: Layout {
    var spacing: CGFloat = 8
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let lines = lines(proposal.width ?? .infinity, subviews)
        return CGSize(width: proposal.width ?? lines.map(\.width).max() ?? 0, height: lines.reduce(0) { $0 + $1.height } + spacing * CGFloat(max(0, lines.count - 1)))
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for line in lines(bounds.width, subviews) {
            var x = bounds.minX
            for index in line.items {
                let size = subviews[index].sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
                subviews[index].place(at: CGPoint(x: x, y: y + (line.height - size.height) / 2), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += line.height + spacing
        }
    }
    private struct Line { var items: [Int] = [], width: CGFloat = 0, height: CGFloat = 0 }
    private nonisolated func lines(_ width: CGFloat, _ subviews: Subviews) -> [Line] {
        var lines: [Line] = [], line = Line()
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(ProposedViewSize(width: width, height: nil))
            if !line.items.isEmpty, line.width + spacing + size.width > width { lines.append(line); line = Line() }
            line.width += (line.items.isEmpty ? 0 : spacing) + size.width
            line.height = max(line.height, size.height); line.items.append(index)
        }
        return line.items.isEmpty ? lines : lines + [line]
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
