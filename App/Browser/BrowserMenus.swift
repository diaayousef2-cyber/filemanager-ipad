import SwiftUI
import FileManagerCore

/// The session menu (profiles, Incognito).
struct BrowserSessionMenu: View {
    @ObservedObject var model: BrowserModel
    var compact: Bool
    var present: (BrowserPanel) -> Void

    var body: some View {
        Menu { BrowserSessionItems(model: model, present: present) } label: {
            if compact { IconLabel(symbol: model.sessionSymbol) }
            else {
                HStack(spacing: 6) {
                    Image(systemName: model.sessionSymbol).foregroundStyle(Color.primary).contentTransition(.symbolEffect(.replace))
                    Text(model.sessionName).foregroundStyle(Color.primary).contentTransition(.opacity)
                }
                .font(.subheadline.weight(.semibold)).lineLimit(1)
                .padding(.horizontal, Design.Space.m).frame(maxWidth: 160, minHeight: 34)
                .background(model.tint.opacity(0.16), in: Capsule())
                .frame(minHeight: Design.Size.touch).padding(.horizontal, Design.Space.xs)
                .contentShape(Rectangle()).contentShape(.hoverEffect, Capsule())
                .hoverEffect(.highlight)
                .motion(Design.Motion.quick, value: model.selectedSession)
            }
        }
        .fixedSize(horizontal: compact, vertical: false)
        .accessibilityLabel("Sessions")
        .accessibilityValue(model.sessionName)
        .accessibilityIdentifier("browser.sessions")
    }
}
private struct BrowserSessionItems: View {
    @ObservedObject var model: BrowserModel
    var present: (BrowserPanel) -> Void
    var body: some View {
        ForEach(model.sessions) { session in
            Button { Design.Motion.run { model.switchSession(session.id) } } label: {
                Label(session.name, systemImage: session.id == model.selectedSession ? "checkmark" : (session.incognito == true ? "eye.slash" : "person.crop.circle"))
            }
        }
        Divider()
        if !model.sessions.contains(where: { $0.incognito == true }) {
            Button("Open Incognito", systemImage: "eye.slash", action: model.enterIncognito)
        }
        Button("Manage Sessions", systemImage: "person.2") { present(.sessions) }
    }
}

/// The page menu (page tools, bookmarks, tabs, settings).
struct BrowserPageMenu: View {
    @ObservedObject var model: BrowserModel
    let tab: UUID
    let compact: Bool
    /// The bars have no room for the sessions: they are here.
    let sessions: Bool
    let context: BrowserBarContext

    var body: some View {
        Menu {
            let url = model.pageURL(tab)
            places(url)
            if let url { page(url) }
            browser
        } label: { IconLabel(symbol: "ellipsis") }
            .accessibilityLabel("Browser actions").accessibilityIdentifier("browser.actions")
    }

    private func places(_ url: URL?) -> some View {
        Section {
            Button("Bookmarks", systemImage: "book") { context.present(.bookmarks) }.accessibilityIdentifier("menu.bookmarks")
            Button("Reading List", systemImage: "eyeglasses") { context.present(.reading) }.accessibilityIdentifier("menu.reading")
            if let url { ShareLink(item: url) { Label("Share Page", systemImage: "square.and.arrow.up") } }
            if url != nil {
                Menu("Keep This Page", systemImage: "bookmark") {
                    Button("Add to Reading List", systemImage: "text.badge.plus") { model.addToReadingList(tab: tab) }.accessibilityIdentifier("menu.addReading")
                    if !model.incognito {
                        let saved = model.bookmark(for: tab) != nil
                        Button(saved ? "Edit Bookmark…" : "Add Bookmark…", systemImage: saved ? "bookmark.fill" : "bookmark") { model.focus(tab); context.present(.addBookmark) }.accessibilityIdentifier("menu.bookmark")
                    }
                }
            }
            if !model.incognito { Button("History", systemImage: "clock") { context.present(.history) } }
        }
    }

    private func share(_ url: URL) -> some View {
        Menu("Save & Print", systemImage: "square.and.arrow.down") {
            Button("Copy Link", systemImage: "link") { UIPasteboard.general.url = url }
            Button("Print…", systemImage: "printer") { model.printPage(tab) }
            Section("Save Page") {
                ForEach(WebpageFormat.allCases, id: \.self) { format in
                    Button("Save as \(format.rawValue)") { model.focus(tab); context.present(.downloads); model.savePage(format) }
                }
            }
            if let center = model.downloads {
                Button("Links on This Page…", systemImage: "list.bullet.rectangle.portrait") { model.focus(tab); center.pasted = url.absoluteString; context.present(.downloads) }
                    .accessibilityIdentifier("menu.links")
            }
        }
    }

    private func page(_ url: URL) -> some View {
        Section {
            let state = model.page(tab), reading = state.article != nil
            Button("Find on Page", systemImage: "magnifyingglass") { model.views[tab]?.findInteraction?.presentFindNavigator(showingReplace: false) }
            if state.readerAvailable || reading { Button(reading ? "Close Reader" : "Show Reader", systemImage: "doc.plaintext") { model.toggleReader(tab) } }
            ControlGroup {
                Button { model.focus(tab); model.zoom(larger: false) } label: { Label("Smaller", systemImage: "minus.magnifyingglass") }
                Button { model.focus(tab); model.zoom(reset: true) } label: { Text("\(model.options(for: tab)?.zoom ?? 100)%") }
                Button { model.focus(tab); model.zoom(larger: true) } label: { Label("Larger", systemImage: "plus.magnifyingglass") }
            }
            Button(model.translator.translating(tab) ? "Show Original" : "Translate Page", systemImage: "translate") { model.toggleTranslation(tab) }
                .accessibilityIdentifier("browser.translate")
            share(url)
            Menu("Page Tools", systemImage: "wrench.and.screwdriver") {
                Button("Images on Page…", systemImage: "photo.on.rectangle.angled") { model.focus(tab); context.present(.images) }
                    .accessibilityIdentifier("browser.images")
                Button("Hide Elements on Page", systemImage: "eye.slash") { model.focus(tab); model.startZapper() }
                    .disabled(model.zapper != nil)
                BrowserModeButton(model: model, tab: tab)
                if model.popupOrigin(tab) != nil {
                    Button("Block This Pop-up…", systemImage: "hand.raised") { model.focus(tab); context.present(.popups) }
                }
                Button("Pop-up Manager", systemImage: "macwindow.badge.plus") { model.focus(tab); context.present(.popups) }
            }
            if state.muted || state.audible {
                Button(state.muted ? "Unmute Tab" : "Mute Tab", systemImage: state.muted ? "speaker.wave.2" : "speaker.slash") { model.toggleMute(tab) }
            }
        }
    }

    private var browser: some View {
        Section {
            if sessions { Menu("Sessions", systemImage: model.sessionSymbol) { BrowserSessionItems(model: model, present: context.present) }.accessibilityIdentifier("browser.sessions") }
            if model.canReopenTab { Button("Reopen Closed Tab", systemImage: "arrow.uturn.backward", action: model.reopenTab) }
            if compact, !sessions, !model.incognito { Button("Open Incognito", systemImage: "eye.slash", action: model.enterIncognito) }
            if model.pageURL(tab) == nil { Button("Pop-up Manager", systemImage: "macwindow.badge.plus") { model.focus(tab); context.present(.popups) } }
            Button("Browser Settings", systemImage: "gearshape") { context.present(.settings) }.accessibilityIdentifier("browser.settings")
        }
    }
}

/// Switches this tab between a website's desktop and mobile version.
struct BrowserModeButton: View {
    @ObservedObject var model: BrowserModel
    let tab: UUID

    var body: some View {
        let desktop = model.options(for: tab)?.websiteMode == .desktop
        Button(desktop ? "Request Mobile Website" : "Request Desktop Website", systemImage: desktop ? "iphone" : "desktopcomputer") {
            var options = model.tab(tab)?.options ?? BrowserTabOptions()
            options.websiteMode = desktop ? .mobile : .desktop
            model.setTabOptions(options, tab: tab)
        }
    }
}
