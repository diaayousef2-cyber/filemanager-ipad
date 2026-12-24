import SwiftUI
import FileManagerCore

/// The sessions, each a card with its tabs looking out of it; add, rename and delete them, and Incognito.
struct BrowserSessionsPanel: View {
    @ObservedObject var model: BrowserModel
    var close: () -> Void
    @State private var name = ""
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
                            Button("Rename Session", systemImage: "pencil") { edit(session) }
                            Button("Delete Session", systemImage: "trash", role: .destructive) { ask(session) }.disabled(saved.count < 2)
                        }
                        .swipeActions {
                            if saved.count > 1 { Button("Delete", systemImage: "trash", role: .destructive) { ask(session) } }
                            Button("Rename", systemImage: "pencil") { edit(session) }.tint(Design.accent)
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
                        Button { model.enterIncognito(); close() } label: { RowLabel("Open Incognito", symbol: "eye.slash.fill", tint: Design.Topic.videos.color) }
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
            TextField("Session name", text: $name).focused($nameFocused).submitLabel(.done).onSubmit(save)
                .frame(minHeight: Design.Size.touch).accessibilityIdentifier("browser.sessionName")
            HStack(spacing: Design.Space.s) {
                Spacer(minLength: 0)
                Button("Cancel") { editing = false }.rowAction()
                Button(renaming == nil ? "Create Session" : "Save Name", action: save).rowAction(prominent: true)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private func row(_ session: BrowserSession) -> some View {
        let open = session.id == model.selectedSession, tint = session.incognito == true ? Design.Topic.videos.color : model.privateLibrary ? Design.Topic.security.color : Design.Topic.web.color
        return Button { model.switchSession(session.id); close() } label: {
            HStack(spacing: Design.Space.m) {
                SymbolTile(symbol: session.incognito == true ? "eye.slash.fill" : "person.fill", tint: tint, filled: open, scale: 1.2)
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
        editing = true
        nameFocused = true
    }

    private func save() {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        model.error = nil
        if let renaming { model.renameSession(renaming.id, name: name) }
        else { model.newSession(name) }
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
