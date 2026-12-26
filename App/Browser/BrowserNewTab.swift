import SwiftUI
import FileManagerCore

/// The + of the browser. It stands at the end of the tabs, directly left of the lock (in the window's corner while there
/// is none), and leaves and returns with the bars like those corners: it does not lie in the strip but over it, on a piece of glass of its
/// own like the two corners, and takes its place from the same measures (`CornerBar`). The strip only keeps the room free
/// (`BrowserNewTabRoom`). So it cannot be covered by the lock, pushed out by tabs, squeezed or scrolled away.
struct BrowserNewTabCorner: View {
    @ObservedObject var model: BrowserModel
    var showOverview: () -> Void
    @State private var opened = 0

    var body: some View {
        CornerBar(spacing: 0) {
            Spacer(minLength: 0).allowsHitTesting(false)
            HoldButton(label: "New Tab", hint: "Show All Tabs", tap: { opened += 1; model.newTab() }, hold: showOverview) {
                BrowserNewTabFace(turns: opened)
            }
            .buttonStyle(.press)
            .help("New Tab")
            .accessibilityValue("\(model.tabs.count) open")
            .accessibilityShowsLargeContentViewer { Label("New Tab", systemImage: "plus") }
            .accessibilityIdentifier("browser.newTab")
        }
        // The bar is a container, or VoiceOver now and then took the whole bar for the button.
        .accessibilityElement(children: .contain)
    }
}

/// The same face in the strip and in the overview, where it stands in the same place.
struct BrowserNewTabFace: View {
    var turns = 0
    var body: some View {
        IconLabel(symbol: "plus")
            .symbolEffect(.bounce, value: turns)
            .frame(width: Design.Size.touch, height: Design.Size.touch)
            .floatingGlass(in: Circle(), interactive: true)
            .fixedSize()
    }
}

/// The room the + takes at the end of the strip.
struct BrowserNewTabRoom: View {
    var body: some View { Color.clear.frame(width: Design.Size.touch, height: Design.Size.touch).allowsHitTesting(false).accessibilityHidden(true) }
}
