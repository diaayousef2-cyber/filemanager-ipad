import SwiftUI
import FileManagerCore

/// The sessions, each a card with its tabs looking out of it; add, rename and delete them, and Incognito.
struct BrowserSessionsPanel: View {
    @ObservedObject var model: BrowserModel
    var close: () -> Void
    @State private var name = ""
    @State private var icon: String?
    @State private var editing = false
    @State private var renaming: BrowserSession?
    @State private var asked: Confirmation?
    @FocusState private var nameFocused: Bool

    private var saved: [BrowserSession] { model.sessions.filter { $0.incognito != true } }

    var body: some View {
        PanelSheet("Sessions", size: .large, onClose: close) {
            CardForm(tint: model.tint) {
                BrowserPanelError(model: model)
                Section {
                    ForEach(saved) { session in
                        row(session).contextMenu {
                            Button("Name & Icon…", systemImage: "pencil") { edit(session) }
                            Button("Delete Session", systemImage: "trash", role: .destructive) { ask(session) }.disabled(saved.count < 2)
                        }
                        .swipeActions {
                            if saved.count > 1 { SwipeRemove("Delete", symbol: "trash") { ask(session) } }
                            Button("Edit", systemImage: "pencil") { edit(session) }.tint(Design.accent)
                        }
                    }
                    if editing { nameField } else {
                        Button { edit(nil) } label: { RowLabel("New Session", symbol: "plus") }.accessibilityIdentifier("browser.newSession")
                    }
                } header: { Text("Saved Sessions") } footer: {
                    Text("Each session keeps its own sign-ins, site storage, tabs, and history.")
                }
                Section {
                    if let session = model.sessions.first(where: { $0.incognito == true }) {
                        row(session)
                        Button { ask(session) } label: { RowLabel("End Incognito", symbol: "eye.slash", destructive: true) }
                    } else {
                        Button { model.enterIncognito(); close() } label: { RowLabel("Open Incognito", symbol: "eye.slash.fill", tint: Design.Topic.calm.color) }
                            .accessibilityIdentifier("browser.incognito.start")
                    }
                } footer: { Text("Incognito tabs and site data are temporary. Files you choose to save stay in Downloads.") }
            }
            .motion(value: model.sessions.map(\.id))
            .motion(value: editing)
            .confirmation($asked)
        }
    }

    private var nameField: some View {
        VStack(alignment: .leading, spacing: Design.Space.s) {
            HStack(spacing: Design.Space.m) {
                SessionTile(mark: sign(icon), filled: true)
                TextField("Session name", text: $name).focused($nameFocused).submitLabel(.done).onSubmit(save)
                    .frame(minHeight: Design.Size.touch).accessibilityIdentifier("browser.sessionName")
            }
            SessionIconPicker(standard: sign(nil), icon: $icon)
            HStack(spacing: Design.Space.s) {
                Spacer(minLength: 0)
                Button("Cancel") { editing = false }.rowAction()
                Button(renaming == nil ? "Create Session" : "Save", action: save).rowAction(prominent: true)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    /// What it would show with this choice; a letter is numbered among the others as they are.
    private func sign(_ icon: String?) -> BrowserSessionMark {
        var all = saved.map { ($0.id, $0.name, $0.icon) }
        let id = renaming?.id ?? UUID()
        if let index = all.firstIndex(where: { $0.0 == id }) { all[index] = (id, name, icon) } else { all.append((id, name, icon)) }
        let index = all.firstIndex { $0.0 == id } ?? 0
        return BrowserSessionMark.marks(all.map { ($0.1, $0.2) })[index]
    }

    private func row(_ session: BrowserSession) -> some View {
        let open = session.id == model.selectedSession, tint = Design.Topic.calm.color
        return Button { model.switchSession(session.id); close() } label: {
            HStack(spacing: Design.Space.m) {
                SessionTile(mark: model.mark(of: session), filled: open)
                VStack(alignment: .leading, spacing: Design.Space.xxs) {
                    Text(session.name).font(.body.weight(.semibold)).foregroundStyle(Color.primary).lineLimit(1)
                    Text(Format.count(session.tabs.count, "tab")).font(.footnote).foregroundStyle(.secondary)
                }
                Spacer(minLength: Design.Space.s)
                SessionIcons(icons: model.icons, tabs: session.tabs)
                if open { Image(systemName: "checkmark").font(.body.weight(.bold)).foregroundStyle(Design.accent).accessibilityHidden(true) }
            }
            .frame(minHeight: 52).contentShape(Rectangle())
        }
        .buttonStyle(.pressCard)
        .accessibilityElement(children: .combine).accessibilityAddTraits(open ? .isSelected : [])
        .listRowBackground(ZStack { Design.panel; tint.opacity(open ? 0.14 : 0) })
    }

    private func ask(_ session: BrowserSession) {
        let private_ = session.incognito == true
        asked = Confirmation(private_ ? "End Incognito?" : "Delete “\(session.name)”?", message: "This clears the session’s tabs, history, sign-ins, and site data. Saved downloads stay in My Files.",
                             action: private_ ? "End Incognito" : "Delete Session") {
            model.error = nil
            model.deleteSession(session.id)
        }
    }

    private func edit(_ session: BrowserSession?) {
        renaming = session
        name = session?.name ?? ""
        icon = session?.icon
        editing = true
        nameFocused = true
    }

    private func save() {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        model.error = nil
        if let renaming { model.renameSession(renaming.id, name: name); model.setSessionIcon(renaming.id, icon) }
        else { model.newSession(name, icon: icon) }
        if model.error == nil { editing = false; nameFocused = false }
    }
}

/// The websites open in a session, one over the other.
private struct SessionIcons: View {
    let icons: SiteIconCache
    let tabs: [BrowserTab]
    var body: some View {
        var seen = Set<String>()
        let shown = tabs.filter { $0.address != "about:blank" && seen.insert(BrowserModel.host($0.address)).inserted }.prefix(4)
        return HStack(spacing: -7) {
            ForEach(shown) { tab in
                SiteIcon(icons: icons, address: tab.address, title: tab.title, size: 16)
                    .frame(width: 26, height: 26).background(Design.inset, in: Circle()).overlay { Circle().strokeBorder(Design.panel, lineWidth: 2) }
            }
        }
        .accessibilityHidden(true)
    }
}
