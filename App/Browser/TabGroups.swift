import SwiftUI
import FileManagerCore

extension BrowserTabGroup.Tint {
    /// A colored dot that keeps its color in menus, with a check mark for the group a tab is in.
    func dot(checked: Bool) -> UIImage {
        UIImage(systemName: checked ? "checkmark.circle.fill" : "circle.fill")?.withTintColor(UIColor(color), renderingMode: .alwaysOriginal) ?? UIImage()
    }
}

/// A tab group being made or changed.
struct TabGroupDraft: Identifiable {
    let id = UUID()
    let modelID: UUID
    let profile: UUID
    var existing: UUID?
    private(set) var originalMembers: Set<UUID> = []
    var name = ""
    var tint: BrowserTabGroup.Tint
    var members: Set<UUID> = []

    @MainActor init(_ model: BrowserModel, members: Set<UUID> = []) {
        modelID = model.tabDragToken; profile = model.selectedSession
        tint = BrowserTabGroup.Tint.allCases[(model.groups.count + 1) % BrowserTabGroup.Tint.allCases.count]
        self.members = members
    }
    @MainActor init(editing group: BrowserTabGroup, in model: BrowserModel) {
        modelID = model.tabDragToken; profile = model.selectedSession
        existing = group.id; name = group.name; tint = group.tint
        let selected = Set(model.tabs.filter { $0.group == group.id }.map(\.id))
        originalMembers = selected; members = selected
    }
}

/// Name, color and tabs of a group.
struct TabGroupEditor: View {
    @ObservedObject var model: BrowserModel
    @State var draft: TabGroupDraft
    var close: () -> Void
    @FocusState private var naming: Bool
    @State private var failure: String?

    private var untitled: String { "Group \(model.groups.count + 1)" }
    private var changed: Bool {
        guard let existing = draft.existing, let group = model.group(existing) else { return false }
        return draft.name != group.name || draft.tint != group.tint || draft.members != draft.originalMembers
    }

    var body: some View {
        PanelSheet(draft.existing == nil ? "New Tab Group" : "Edit Group", size: .small, close: .cancel, unsaved: changed,
                   confirm: PanelAction(draft.existing == nil ? "Create" : "Save", id: "group.save", action: save), onClose: close) {
            CardForm(tint: draft.tint.color) {
                Section {
                    HStack(spacing: Design.Space.m) {
                        SymbolTile(symbol: "square.on.square", tint: draft.tint.color, filled: true, scale: 1.2)
                        TextField(untitled, text: $draft.name).font(.headline).focused($naming).submitLabel(.done).onSubmit(save)
                            .frame(minHeight: Design.Size.touch).accessibilityIdentifier("group.name")
                        if !draft.members.isEmpty { FactChip(Format.count(draft.members.count, "tab"), tint: draft.tint.color, value: Double(draft.members.count)) }
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 44), spacing: 6)], spacing: 6) {
                        ForEach(BrowserTabGroup.Tint.allCases) { tint in swatch(tint) }
                    }
                }
                Section {
                    // A pinned tab is in no group.
                    ForEach(model.stripTabs) { tab in row(tab) }
                } header: { Text("Tabs in This Group") } footer: {
                    if draft.existing == nil, draft.members.isEmpty { Text("Choose tabs to put in it, or create it empty: it then opens with a new tab.") }
                }
            }
            .motion(Design.Motion.quick, value: draft.tint)
            .motion(Design.Motion.quick, value: draft.members)
            .onAppear { if draft.existing == nil { naming = true } }
            .message("Couldn’t Save Tab Group", $failure)
        }
    }

    private func swatch(_ tint: BrowserTabGroup.Tint) -> some View {
        let chosen = draft.tint == tint
        return Button { Haptics.select(); draft.tint = tint } label: {
            Circle().fill(tint.color).frame(width: 30, height: 30)
                .overlay { if chosen { Image(systemName: "checkmark").font(.footnote.weight(.bold)).foregroundStyle(Design.onAccent).arrives(scale: 0.4) } }
                .padding(4)
                .overlay { Circle().strokeBorder(tint.color.opacity(chosen ? 0.7 : 0), lineWidth: 2) }
                .frame(width: 44, height: 44).contentShape(Circle())
        }
        .buttonStyle(.press)
        .accessibilityLabel(tint.title).accessibilityAddTraits(chosen ? .isSelected : [])
    }

    private func row(_ tab: BrowserTab) -> some View {
        let member = draft.members.contains(tab.id)
        return Button { Haptics.select(); if member { draft.members.remove(tab.id) } else { draft.members.insert(tab.id) } } label: {
            SiteRow(icons: model.icons, address: tab.address, title: tab.title) { SelectionMark(selected: member) }
        }
        .buttonStyle(.pressCard)
        .accessibilityAddTraits(member ? .isSelected : [])
    }

    private func save() {
        Design.Motion.run {
            do { _ = try model.applyGroup(draft); close() }
            catch { failure = error.localizedDescription }
        }
    }
}
