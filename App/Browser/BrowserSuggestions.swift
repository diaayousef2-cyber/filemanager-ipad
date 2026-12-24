import Observation
import SwiftUI
import FileManagerCore

struct AddressSuggestions {
    let bounds: Anchor<CGRect>
    let content: AnyView
}

struct AddressSuggestionsKey: PreferenceKey {
    static var defaultValue: AddressSuggestions? { nil }

    static func reduce(value: inout AddressSuggestions?, nextValue: () -> AddressSuggestions?) {
        value = nextValue() ?? value
    }
}

/// Finds open tabs, bookmarks and history for what is typed. A new keystroke cancels only its predecessor's search: the
/// immutable snapshot of the profile is built once for each time the address is edited.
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

    func look(for text: String, in model: BrowserModel, tab: UUID) {
        lookup?.cancel()
        guard model.preferences.suggestions, !text.isEmpty, text != model.pageURL(tab)?.absoluteString else { if !found.isEmpty { found = [] }; return }
        let session = model.selectedSession
        lookup = Task {
            do { try await Task.sleep(for: .milliseconds(70)) } catch { return }
            guard model.browsingAvailable, model.selectedSession == session else { return }
            let running = index(model, session: session, tab: tab)
            guard let index = await running.value, !Task.isCancelled,
                  let result = try? await BackgroundWork.run({ index.rank(text, limit: 7) }),
                  !Task.isCancelled, model.browsingAvailable, model.selectedSession == session else { return }
            found = result
        }
    }

    private func index(_ model: BrowserModel, session: UUID, tab: UUID) -> Task<BrowserSuggestion.Index?, Never> {
        if profile == session, let build { return build }
        build?.cancel()
        let tabs = model.tabs.filter { $0.id != tab }.map { (id: $0.id, title: $0.title, address: $0.address) }
        let bookmarks = model.incognito ? [] : model.bookmarks.items
        let history = model.incognito ? [] : model.sessionEntries
        let next = Task { try? await BackgroundWork.run { BrowserSuggestion.Index(tabs: tabs, bookmarks: bookmarks, history: history) } }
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
        .frame(height: CGFloat(min(6, found.count + 1)) * row + Design.Space.s)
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
