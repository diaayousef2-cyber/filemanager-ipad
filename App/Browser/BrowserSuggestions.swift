import Observation
import SwiftUI
import FileManagerCore

struct AddressSuggestions {
    let bounds: Anchor<CGRect>
    let content: AnyView
}

extension EnvironmentValues {
    /// What is free between the address and the keyboard.
    @Entry var suggestionRoom = CGFloat.infinity
}
/// How much of the screen's lower edge the keyboard covers, for the one list that must stay above it: the browser itself does not
/// move for the keyboard. Zero while it floats or a real one is attached.
struct KeyboardCover: ViewModifier {
    @Binding var height: CGFloat
    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
                guard let frame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue, let screen = (note.object as? UIScreen)?.bounds else { return }
                set(frame.width > screen.width * 0.9 ? max(0, screen.maxY - frame.minY) : 0)
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in set(0) }
    }
    private func set(_ value: CGFloat) { if height != value { Design.Motion.run { height = value } } }
}

struct AddressSuggestionsKey: PreferenceKey {
    static var defaultValue: AddressSuggestions? { nil }

    static func reduce(value: inout AddressSuggestions?, nextValue: () -> AddressSuggestions?) {
        value = nextValue() ?? value
    }
}

/// Finds open tabs, bookmarks and history for what is typed. The immutable snapshot of the profile is prepared off the
/// main thread as soon as the address is edited; a keystroke then only reads it, and cancels its predecessor's search.
@MainActor @Observable final class SuggestionFinder {
    private(set) var found: [BrowserSuggestion] = []
    @ObservationIgnored private var lookup: Task<Void, Never>?
    @ObservationIgnored private var build: Task<BrowserSuggestion.Index?, Never>?
    @ObservationIgnored private var profile: UUID?
    /// A snapshot exists: changed bookmarks or history make it stale.
    var prepared: Bool { build != nil }

    func discard() {
        lookup?.cancel(); lookup = nil
        build?.cancel(); build = nil; profile = nil
        if !found.isEmpty { found = [] }
    }

    /// The address is about to be edited: by the first letter everything is ready.
    func prepare(in model: BrowserModel, tab: UUID) {
        guard model.preferences.suggestions, model.browsingAvailable else { return }
        _ = index(model, session: model.selectedSession, tab: tab)
    }

    func look(for text: String, in model: BrowserModel, tab: UUID) {
        lookup?.cancel()
        guard model.preferences.suggestions, model.browsingAvailable, !text.isEmpty, text != model.pageURL(tab)?.absoluteString else { if !found.isEmpty { found = [] }; return }
        let session = model.selectedSession, running = index(model, session: session, tab: tab)
        // Cancelled by the next letter: a late answer never takes the place of a newer one.
        lookup = Task {
            guard let index = await running.value, !Task.isCancelled,
                  let result = try? await BackgroundWork.run({ index.rank(text, limit: 7) }),
                  !Task.isCancelled, model.browsingAvailable, model.selectedSession == session else { return }
            if found != result { found = result }
        }
    }

    private func index(_ model: BrowserModel, session: UUID, tab: UUID) -> Task<BrowserSuggestion.Index?, Never> {
        if profile == session, let build { return build }
        build?.cancel()
        let tabs = model.tabs.filter { $0.id != tab }.map { (id: $0.id, title: $0.title, address: $0.address) }
        // Handed over as they are: choosing this session's visits happens on the worker too.
        let bookmarks = model.incognito ? [] : model.bookmarks.items
        let history = model.incognito ? [] : model.history.entries
        let next = Task { () -> BrowserSuggestion.Index? in try? await BackgroundWork.run { BrowserSuggestion.Index(tabs: tabs, bookmarks: bookmarks, history: history, session: session) } }
        profile = session; build = next
        return next
    }
}

/// Under the address while typing: where Return goes, then what was found.
struct AddressSuggestionList: View {
    let model: BrowserModel
    let tab: UUID
    let entry: String
    let found: [BrowserSuggestion]
    let submit: () -> Void
    let done: () -> Void
    @ScaledMetric(relativeTo: .body) private var row: CGFloat = 52
    @Environment(\.suggestionRoom) private var room

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if let resolution = BrowserInput.resolve(entry, shortcuts: model.preferences.shortcuts) {
                    Button(action: submit) { go(resolution) }.accessibilityIdentifier("browser.suggestion.go")
                }
                ForEach(found) { item in
                    Button { open(item) } label: { line(item) }.accessibilityIdentifier("browser.suggestion")
                }
            }
            .padding(.vertical, Design.Space.xs)
        }
        .scrollBounceBehavior(.basedOnSize)
        .buttonStyle(.pressCard)
        // Never under the keyboard, where the last rows could not be reached.
        .frame(height: max(row * 1.5, min(room, CGFloat(min(6, found.count + 1)) * row + Design.Space.s)))
        .cardSurface()
        .clipShape(.rounded(Design.Radius.card))
        .elevation(.lifted)
        .motion(Design.Motion.quick, value: found.count)
    }

    private func go(_ resolution: BrowserInput.Resolution) -> some View {
        HStack(spacing: Design.Space.m) {
            SymbolTile(symbol: symbol(resolution), filled: true)
            Text(title(resolution)).font(.body.weight(.semibold)).lineLimit(1)
            Spacer(minLength: 0)
            KeyHint(.return, [])
        }
        .padding(.horizontal, Design.Space.m).frame(minHeight: row).contentShape(Rectangle()).hovers(.highlight, radius: Design.Radius.tile)
    }
    private func line(_ item: BrowserSuggestion) -> some View {
        SiteRow(icons: model.icons, address: item.address, title: item.title) { source(item.source) }
            .padding(.horizontal, Design.Space.m).frame(minHeight: row).hovers(.highlight, radius: Design.Radius.tile)
    }
    @ViewBuilder private func source(_ source: BrowserSuggestion.Source) -> some View {
        switch source {
        case .tab: FactChip("Switch to Tab", symbol: "square.on.square", tint: Design.Topic.web.color)
        case .bookmark: FactChip("Bookmark", symbol: "bookmark.fill", tint: Design.Topic.documents.color)
        case .history: RowSign("clock")
        }
    }
    private func open(_ item: BrowserSuggestion) {
        done()
        model.noteChoice(typed: entry, address: item.address)
        if case .tab(let id) = item.source, model.tabs.contains(where: { $0.id == id && $0.address == item.address }) { model.selectTab(id) }
        else { model.navigate(item.address, in: tab) }
    }

    private func symbol(_ resolution: BrowserInput.Resolution) -> String {
        switch resolution {
        case .address: "arrow.up.right"
        case .shortcut: "bolt.fill"
        case .search: "magnifyingglass"
        }
    }
    private func title(_ resolution: BrowserInput.Resolution) -> String {
        switch resolution {
        case .address(let url): "Go to " + BrowserModel.host(url)
        case .shortcut(_, let keyword):
            "Search " + (model.preferences.shortcuts.first { $0.keyword == keyword }?.name ?? keyword) + " for “" + entry.drop { !$0.isWhitespace }.trimmingCharacters(in: .whitespaces) + "”"
        case .search(let query): "Search \(model.preferences.searchEngine.rawValue) for “\(query)”"
        }
    }
}
