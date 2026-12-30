import SwiftUI
import FileManagerCore

/// How the open place shows its rows. The list behind follows every change as it is made.
struct ViewOptionsButton: View {
    @State private var shown = false
    var body: some View {
        Button("View Options", systemImage: "line.3.horizontal.decrease") { shown = true }
            .accessibilityLabel("View options").accessibilityIdentifier("explorer.view")
            .popover(isPresented: $shown) { ViewOptionsPanel() }
    }
}

private struct ViewOptionsPanel: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        @Bindable var model = model
        let display = model.display, source = model.source
        PanelSheet("View", size: .popover, close: .none) {
            CardForm {
                Section {
                    FilterPills(options: ExplorerLayout.allCases.map { .init(value: $0, title: $0.title, symbol: $0.symbol) }, selection: $model.display.layout)
                    if display.layout == .grid {
                        ValueSlider("Size", value: Binding(get: { model.sizing ?? model.display.tileSize }, set: { if model.sizing != nil { model.sizing = $0 } else { model.display.tileSize = TileSize.settled($0) } }),
                                    in: TileSize.range, usual: TileSize.usual, typed: TileSize.range, low: "square.grid.3x3", high: "square.grid.2x2",
                                    id: "view.size", format: { "\(Int($0.rounded())) pt" }, editing: { model.changeSize($0) })
                            // Closed under the finger: what it showed last counts.
                            .onDisappear { model.changeSize(false) }
                    }
                }
                Section("Sort By") {
                    ForEach(source.sortKeys, id: \.self) { key in SortRow(key: key, title: source.sortTitle(key), chosen: model.effectiveSort == key, display: $model.display) }
                }
                if source.abilities.contains(.group) {
                    Section("Sections") {
                        SettingToggle("Group by Kind", symbol: "square.grid.3x1.below.line.grid.1x2", isOn: $model.display.grouped)
                        if display.grouped {
                            NavigationLink { KindOrderEditor() } label: { RowLabel("Kind Order", symbol: "arrow.up.arrow.down") }
                            if !model.collapsedSections.isEmpty {
                                Button("Unfold All Sections", systemImage: "chevron.down.2") { model.collapsedSections = [] }
                            }
                        }
                    }
                }
                Section("Names and Tiles") {
                    SettingToggle("Show File Extensions", symbol: "doc.badge.ellipsis", isOn: $model.display.showExtensions)
                    SettingToggle("Names on Photos and Videos", symbol: "character.textbox", isOn: Binding(get: { !model.display.hideNames }, set: { model.display.hideNames = !$0 }))
                    SettingToggle("Large Video Tiles", symbol: "rectangle.expand.vertical", isOn: $model.display.largeVideos).disabled(!display.grouped)
                }
            }
        }
    }
}

/// Chooses a sort; the chosen one turns its direction around.
private struct SortRow: View {
    let key: SortKey
    let title: String
    /// The sort in effect, which is not the stored one where nothing can be arranged by hand.
    let chosen: Bool
    @Binding var display: ListingDisplay
    var body: some View {
        Button {
            Haptics.select()
            if !chosen { display.sort = key } else if key != .manual { display.ascending.toggle() }
        } label: {
            HStack(spacing: Design.Space.m) {
                Label(title, systemImage: key.symbol).fontWeight(chosen ? .semibold : .regular)
                Spacer(minLength: Design.Space.s)
                if chosen, key != .manual {
                    Text(display.ascending ? key.ascendingTitle : key.descendingTitle).font(.subheadline).foregroundStyle(.secondary)
                    Image(systemName: display.ascending ? "arrow.up" : "arrow.down").font(.footnote.weight(.bold)).contentTransition(.symbolEffect(.replace))
                } else if chosen { Image(systemName: "checkmark").font(.footnote.weight(.bold)) }
            }
            .foregroundStyle(chosen ? Design.accent : Color.primary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .motion(Design.Motion.quick, value: chosen).motion(Design.Motion.quick, value: display.ascending)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title).accessibilityAddTraits(chosen ? [.isButton, .isSelected] : .isButton)
        .accessibilityValue(chosen ? (display.ascending ? key.ascendingTitle : key.descendingTitle) : "")
        .accessibilityHint(chosen && key != .manual ? "Turns the order around." : "")
    }
}
