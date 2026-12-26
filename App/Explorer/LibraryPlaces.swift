import SwiftUI
import FileManagerCore

private enum LibraryPlace: String, CaseIterable, Identifiable {
    case trash, settings
    var id: String { rawValue }
    var title: String { self == .trash ? "Recently Deleted" : "Settings" }
    var symbol: String { self == .trash ? "trash" : "gearshape" }
}

/// Recently Deleted and Settings: small, beside the big title of the top level. Items dropped on Recently Deleted go there.
struct LibraryPlaces: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        HStack(spacing: Design.Space.s) {
            ForEach(LibraryPlace.allCases) { place in PlaceButton(place: place, count: place == .trash ? model.trashCount ?? 0 : 0) }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }
}

private struct PlaceButton: View {
    @EnvironmentObject private var model: AppModel
    let place: LibraryPlace
    let count: Int
    @State private var targeted = false
    var body: some View {
        let tint = targeted ? Design.danger : Design.Topic.calm.color
        Button(action: open) {
            HStack(spacing: 6) {
                Image(systemName: targeted ? place.symbol + ".fill" : place.symbol).font(.body.weight(.semibold)).contentTransition(.symbolEffect(.replace))
                if place == .trash, count > 0 { RollingText(count).font(.footnote.weight(.bold)) }
            }
            .foregroundStyle(tint.mix(with: .primary, by: 0.35))
            .padding(.horizontal, Design.Space.m).frame(minWidth: Design.Size.touch, minHeight: Design.Size.touch)
            .background(tint.opacity(targeted ? 0.3 : 0.14), in: Capsule())
            .overlay { Capsule().strokeBorder(targeted ? tint : Design.border, lineWidth: targeted ? 2 : 0.75) }
            .contentShape(Capsule())
        }
        .buttonStyle(.press).hovers(.lift, radius: Design.Size.touch / 2)
        .contextMenu {
            Button("Open", systemImage: place.symbol, action: open)
            if place == .trash {
                Button("Empty Recently Deleted", systemImage: "trash.slash", role: .destructive) { model.confirmation = .emptyTrash }.disabled(count == 0)
            }
        }
        .takesRows(place == .trash ? .trash : nil, targeted: $targeted)
        .scaleEffect(targeted ? 1.15 : 1).motion(Design.Motion.lift, value: targeted).motion(Design.Motion.quick, value: count)
        .help(place.title)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(place.title)
        .accessibilityValue(place == .trash ? (count == 0 ? "Empty" : Format.count(count, "item")) : "")
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(place == .trash ? "Opens Recently Deleted. Drop items here to delete them." : "Opens Settings.")
        .accessibilityIdentifier("place." + place.rawValue)
        .accessibilityShowsLargeContentViewer { Label(place.title, systemImage: place.symbol) }
    }
    private func open() { if place == .trash { model.show(.trash) } else { model.openSettings() } }
}
