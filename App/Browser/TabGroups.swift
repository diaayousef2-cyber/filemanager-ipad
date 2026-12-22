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

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Group \(model.groups.count + 1)", text: $draft.name).focused($naming).submitLabel(.done).onSubmit(save)
                        .frame(minHeight: 44).accessibilityIdentifier("group.name")
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 44), spacing: 6)], spacing: 6) {
                        ForEach(BrowserTabGroup.Tint.allCases) { tint in swatch(tint) }
                    }
                    .motion(Design.Motion.quick, value: draft.tint)
                }
                Section {
                    ForEach(model.tabs) { tab in row(tab) }
                } header: { Text("Tabs in This Group") } footer: {
                    if draft.existing == nil, draft.members.isEmpty { Text("Choose tabs to put in it, or create it empty: it then opens with a new tab.") }
                }
                .motion(Design.Motion.quick, value: draft.members)
            }
            .appNavigationTitle(draft.existing == nil ? "New Tab Group" : "Edit Group")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: close) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(draft.existing == nil ? "Create" : "Save", action: save).accessibilityIdentifier("group.save")
                }
            }
            .onAppear { if draft.existing == nil { naming = true } }
            .alert("Couldn’t Save Tab Group", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button("OK") { failure = nil }
            } message: { Text(failure ?? "") }
        }
        .presentationDetents([.medium, .large])
    }

    private func swatch(_ tint: BrowserTabGroup.Tint) -> some View {
        let chosen = draft.tint == tint
        return Button { draft.tint = tint } label: {
            Circle().fill(tint.color).frame(width: 30, height: 30)
                .overlay { if chosen { Image(systemName: "checkmark").font(.footnote.weight(.bold)).foregroundStyle(.white).arrives(scale: 0.4) } }
                .padding(4)
                .overlay { Circle().strokeBorder(tint.color.opacity(chosen ? 0.7 : 0), lineWidth: 2) }
                .frame(width: 44, height: 44).contentShape(Circle())
        }
        .buttonStyle(.press)
        .accessibilityLabel(tint.title).accessibilityAddTraits(chosen ? .isSelected : [])
    }

    private func row(_ tab: BrowserTab) -> some View {
        let member = draft.members.contains(tab.id)
        return Button { if member { draft.members.remove(tab.id) } else { draft.members.insert(tab.id) } } label: {
            HStack(spacing: 12) {
                SiteIcon(icons: model.icons, address: tab.address, title: tab.title, size: 22)
                Text(tab.title).lineLimit(1)
                Spacer(minLength: 0)
                SelectionMark(selected: member)
            }
            .frame(minHeight: 44).contentShape(Rectangle())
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
