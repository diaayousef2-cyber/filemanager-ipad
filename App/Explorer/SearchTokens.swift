import SwiftUI
import FileManagerCore

/// Filters that sit beside the search text: kind, size and date. Typing part of a
/// token's name ("vid", "large", "week") suggests it.
enum SearchToken: Identifiable, Hashable, Sendable {
    case kind(FileKind)
    case largerThan(Int64)
    case modified(Period)

    enum Period: String, CaseIterable, Sendable {
        case today, week, month, year
        var title: String {
            switch self {
            case .today: return "Today"
            case .week: return "This Week"
            case .month: return "This Month"
            case .year: return "This Year"
            }
        }
        func start(now: Date, calendar: Calendar) -> Date {
            let component: Calendar.Component
            switch self {
            case .today: return calendar.startOfDay(for: now)
            case .week: component = .weekOfYear
            case .month: component = .month
            case .year: component = .year
            }
            return calendar.dateInterval(of: component, for: now)?.start ?? calendar.startOfDay(for: now)
        }
    }

    var id: String {
        switch self {
        case .kind(let kind): return "kind." + kind.rawValue
        case .largerThan(let bytes): return "size.\(bytes)"
        case .modified(let period): return "date." + period.rawValue
        }
    }
    var title: String {
        switch self {
        case .kind(let kind): return kind.groupTitle
        case .largerThan(let bytes): return "Larger than " + Format.bytes(bytes)
        case .modified(let period): return "Changed " + period.title.lowercased()
        }
    }
    var symbol: String {
        switch self {
        case .kind(let kind): return kind.symbol
        case .largerThan: return "externaldrive"
        case .modified: return "calendar"
        }
    }
    /// Extra words that find the token while typing.
    private var keywords: [String] {
        switch self {
        case .kind(.image): return ["image", "picture", "photo"]
        case .kind(.video): return ["movie", "film", "clip"]
        case .kind(.audio): return ["music", "song", "sound"]
        case .largerThan: return ["size", "large", "big"]
        case .modified: return ["date", "modified", "changed", "recent"]
        default: return []
        }
    }
    static let all: [SearchToken] = {
        var tokens: [SearchToken] = []
        for kind in KindOrder.standard where kind != .folder { tokens.append(.kind(kind)) }
        tokens.append(.kind(.folder))
        tokens.append(.largerThan(100 * 1_000_000))
        tokens.append(.largerThan(1_000_000_000))
        for period in Period.allCases { tokens.append(.modified(period)) }
        return tokens
    }()

    /// Suggestions for the typed text, without tokens already chosen. With no text, the most
    /// useful few; while typing, every match.
    static func suggestions(for text: String, excluding chosen: [SearchToken]) -> [SearchToken] {
        let used = Set(chosen)
        let needle = text.trimmingCharacters(in: .whitespaces).lowercased()
        let candidates = all.filter { !used.contains($0) }
        guard !needle.isEmpty else { return Array(candidates.prefix(8)) }
        return candidates.filter { token in
            token.title.lowercased().contains(needle) || token.keywords.contains { $0.hasPrefix(needle) }
        }
    }

    /// Text plus tokens as one filter. Several kinds are alternatives; the other tokens combine.
    static func query(text: String, tokens: [SearchToken], now: Date = Date(), calendar: Calendar = .current) -> ItemQuery {
        var query = ItemQuery(text: text)
        for token in tokens {
            switch token {
            case .kind(let kind): query.kinds.insert(kind)
            case .largerThan(let bytes): query.minimumSize = max(query.minimumSize ?? 0, bytes)
            case .modified(let period):
                let start = period.start(now: now, calendar: calendar)
                query.modifiedAfter = max(query.modifiedAfter ?? .distantPast, start)
            }
        }
        return query
    }
}

extension SortKey {
    var symbol: String {
        switch self {
        case .name: return "textformat"
        case .imported: return "square.and.arrow.down"
        case .created: return "calendar.badge.plus"
        case .date: return "calendar"
        case .size: return "externaldrive"
        case .length: return "timer"
        case .kind: return "square.grid.2x2"
        case .manual: return "hand.draw"
        }
    }
    /// Words for the two directions, as people say them.
    var ascendingTitle: String {
        switch self {
        case .name, .kind: return "A to Z"
        case .imported, .created, .date: return "Oldest First"
        case .size: return "Smallest First"
        case .length: return "Shortest First"
        case .manual: return "As Arranged"
        }
    }
    var descendingTitle: String {
        switch self {
        case .name, .kind: return "Z to A"
        case .imported, .created, .date: return "Newest First"
        case .size: return "Largest First"
        case .length: return "Longest First"
        case .manual: return "As Arranged"
        }
    }
}

/// Drag-to-reorder editor for the kind sections.
struct KindOrderEditor: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        @Bindable var model = model
        CardList(tint: Design.Topic.text.color) {
            Section {
                SettingToggle("Group by Kind", symbol: "square.grid.3x1.below.line.grid.1x2", isOn: $model.groupByKind)
            } footer: {
                Text("Folders and files appear in sections by kind, in the order below. Tap a section header in a folder to fold it.")
            }
            Section("Order") {
                ForEach(model.kindOrder.kinds, id: \.self) { kind in
                    RowLabel(kind.groupTitle, symbol: kind.symbol, tint: Design.color(kind)).accessibilityIdentifier("kindOrder." + kind.rawValue)
                }
                .onMove { offsets, destination in model.kindOrder.move(fromOffsets: offsets, toOffset: destination) }
            }
            .disabled(!model.groupByKind)
            Section {
                Button("Restore Default Order", systemImage: "arrow.counterclockwise") { Design.Motion.run { model.kindOrder = KindOrder() } }
                    .disabled(model.kindOrder == KindOrder())
            }
        }
        .environment(\.editMode, .constant(.active))
        .appNavigationTitle("Kind Order")
        .navigationBarTitleDisplayMode(.inline)
    }
}
