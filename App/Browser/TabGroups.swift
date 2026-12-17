import SwiftUI
import FileManagerCore

/// The plus button: a tap opens a tab; holding it opens the tab groups.
struct NewTabMenu<Content: View>: View {
    @ObservedObject var model: BrowserModel
    var newTab: () -> Void
    var showGroup: (UUID) -> Void
    var newGroup: () -> Void
    @ViewBuilder var label: Content

    var body: some View {
        Menu {
            Section("Tab Groups") {
                ForEach(model.groups) { group in
                    Button { showGroup(group.id) } label: {
                        Label { Text("\(group.name) · \(model.tabs.count { $0.group == group.id })") } icon: { Image(uiImage: group.tint.dot) }
                    }
                }
                Button("New Tab Group…", systemImage: "plus.square.on.square", action: newGroup)
                    .disabled(model.groups.count >= BrowserTabGroup.maximum)
            }
            if let group = model.group(model.activeTab.group) {
                Button("New Tab in “\(group.name)”", systemImage: "plus") { model.newTab(); model.setGroup(group.id, for: model.selectedTab) }
            }
            Button("Reopen Closed Tab", systemImage: "arrow.uturn.backward", action: model.reopenTab).disabled(!model.canReopenTab)
            if !model.incognito { Button("New Incognito Tab", systemImage: "eye.slash") { model.enterIncognito() } }
        } label: { label } primaryAction: { newTab() }
            .accessibilityLabel("New tab")
            .accessibilityHint("Hold for tab groups")
    }
}

extension BrowserTabGroup.Tint {
    /// A colored dot that keeps its color in menus.
    var dot: UIImage {
        UIImage(systemName: "circle.fill")?.withTintColor(UIColor(color), renderingMode: .alwaysOriginal) ?? UIImage()
    }
}

/// A tab group being made or changed.
struct TabGroupDraft: Identifiable {
    let id = UUID()
    var existing: UUID?
    var name = ""
    var tint: BrowserTabGroup.Tint
    var members: Set<UUID> = []

    @MainActor init(_ model: BrowserModel, members: Set<UUID> = []) {
        tint = BrowserTabGroup.Tint.allCases[(model.groups.count + 1) % BrowserTabGroup.Tint.allCases.count]
        self.members = members
    }
    @MainActor init(editing group: BrowserTabGroup, in model: BrowserModel) {
        existing = group.id; name = group.name; tint = group.tint
        members = Set(model.tabs.filter { $0.group == group.id }.map(\.id))
    }
}

/// Name, color and tabs of a group.
struct TabGroupEditor: View {
    @ObservedObject var model: BrowserModel
    @State var draft: TabGroupDraft
    var close: () -> Void
    @FocusState private var naming: Bool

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
            .navigationTitle(draft.existing == nil ? "New Tab Group" : "Edit Group")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: close) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(draft.existing == nil ? "Create" : "Save", action: save).accessibilityIdentifier("group.save")
                }
            }
            .onAppear { if draft.existing == nil { naming = true } }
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
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        Design.Motion.run {
            if let id = draft.existing {
                model.updateGroup(id, name: name, tint: draft.tint)
                for tab in model.tabs {
                    if draft.members.contains(tab.id) { model.setGroup(id, for: tab.id) } else if tab.group == id { model.setGroup(nil, for: tab.id) }
                }
            } else if let id = model.newGroup(name.isEmpty ? "Group \(model.groups.count + 1)" : name, tint: draft.tint, tabs: Array(draft.members)), draft.members.isEmpty {
                model.newTab()
                model.setGroup(id, for: model.selectedTab)
            }
        }
        close()
    }
}
