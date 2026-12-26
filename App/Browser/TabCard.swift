import SwiftUI
import FileManagerCore

/// The measures every card of the overview shares.
enum CardMetrics {
    static let inset: CGFloat = 2, title: CGFloat = 40
    static let corner = Design.Radius.tile - inset

    /// The picture's part of a card.
    static func picture(in card: CGRect) -> CGRect {
        CGRect(x: card.minX + inset, y: card.minY + inset + title, width: card.width - inset * 2, height: max(0, card.height - title - inset * 2))
    }
}

/// A title row over a 4:3 picture.
struct CardShell<Title: View, Picture: View>: View {
    var fill: Color
    @ViewBuilder var title: Title
    @ViewBuilder var picture: Picture

    var body: some View {
        VStack(spacing: 0) {
            title.frame(maxWidth: .infinity).frame(height: CardMetrics.title)
            Color.clear.aspectRatio(4 / 3, contentMode: .fit)
                .overlay(alignment: .top) { picture }
                .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: CardMetrics.corner, bottomTrailingRadius: CardMetrics.corner, style: .continuous))
        }
        .padding(CardMetrics.inset)
        .background { ZStack { RoundedRectangle.rounded().fill(Design.panel); RoundedRectangle.rounded().fill(fill) } }
    }
}

/// What a tab shows, from its last picture, or its icon and name when there is none.
struct TabPicture: View {
    let model: BrowserModel
    @ObservedObject var snapshots: BrowserSnapshotCache
    let tab: BrowserTab
    var full = true

    var body: some View {
        GeometryReader { space in
            ZStack(alignment: .top) {
                Design.canvas
                if let image = full ? snapshots.full(tab.id) : snapshots.images[tab.id] {
                    Image(uiImage: image).resizable().scaledToFill()
                        .frame(width: space.size.width, height: space.size.height, alignment: .top).clipped()
                } else {
                    // No picture yet: the website's icon on the light of its own color.
                    let host = URL(string: tab.address)?.host
                    PageBackground(tint: host.map { SiteIcon.tint(SiteIconCache.key($0)) } ?? model.tint)
                    VStack(spacing: Design.Space.s) {
                        SiteIcon(icons: model.icons, address: tab.address, title: tab.title, size: 44)
                        Text(host ?? "New Tab").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .frame(width: space.size.width, height: space.size.height)
                }
            }
        }
    }
}

/// One tab: its picture, icon, title, actions menu and close button. Drag to reorder; swipe sideways to close.
/// (Actions are a menu button, not a long-press menu, so the long-press stays free for dragging.)
struct TabCard: View {
    private let model: BrowserModel
    private let snapshots: BrowserSnapshotCache
    private let tab: BrowserTab
    private let selected: Bool
    private let tint: Color?
    /// Its page is still on the way into the card.
    private let hidden: Bool
    private let open: () -> Void
    private let newGroup: () -> Void
    @State private var swipe: CGFloat = 0
    /// False again also when the system takes the finger away (the card is picked up, a call comes): nobody says the swipe ended.
    @GestureState private var swiping = false
    @State private var leaving = false
    @State private var target = false
    @State private var cardWidth: CGFloat = 0
    @Environment(\.layoutDirection) private var direction
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// What it shows of the browser comes as values: a change in one tab does not draw the others again.
    init(model: BrowserModel, snapshots: BrowserSnapshotCache, tab: BrowserTab, hidden: Bool, open: @escaping () -> Void, newGroup: @escaping () -> Void) {
        self.model = model; self.snapshots = snapshots; self.tab = tab; self.hidden = hidden; self.open = open; self.newGroup = newGroup
        selected = tab.id == model.selectedTab
        tint = model.group(tab.group)?.tint.color
    }

    var body: some View {
        CardShell(fill: tint?.opacity(0.22) ?? .clear) { title } picture: { picture }
            .overlay {
                RoundedRectangle.rounded()
                    .strokeBorder(target || selected ? Design.accent : Design.border, lineWidth: selected || target ? 3 : 0.75)
                    .allowsHitTesting(false)
            }
            .elevation(selected ? .floating : .raised)
            .scaleEffect(target && !reduceMotion ? 1.04 : 1)
            .motion(Design.Motion.quick, value: target)
            .motion(Design.Motion.quick, value: selected)
            .offset(x: swipe)
            .rotationEffect(.degrees(reduceMotion ? 0 : Double(swipe) / 60), anchor: .bottom)
            .opacity(1 - min(0.7, abs(swipe) / 300))
            .simultaneousGesture(DragGesture(minimumDistance: 24).updating($swiping) { _, now, _ in now = true }.onChanged { value in
                guard !tab.isPinned, abs(value.translation.width) > abs(value.translation.height) * 1.4 else { return }
                swipe = value.translation.width
            }.onEnded { value in
                guard swipe != 0 else { return }
                // Back towards the middle at the end: thought better of it.
                if value.velocity.width * (swipe < 0 ? -1 : 1) > -150, abs(swipe) > 120 || abs(value.predictedEndTranslation.width) > 280 {
                    leaving = true
                    Haptics.tap()
                    let end: CGFloat = swipe < 0 ? -600 : 600
                    Design.Motion.release(velocity: value.velocity.width, distance: end - swipe) { swipe = end } then: { model.closeTab(tab.id) }
                } else {
                    Design.Motion.release(.lift, velocity: value.velocity.width, distance: -swipe) { swipe = 0 }
                }
            })
            .onChange(of: swiping) { _, now in if !now, swipe != 0, !leaving { Design.Motion.run(Design.Motion.lift) { swipe = 0 } } }
            .draggable(BrowserTabDrag(owner: model.tabDragToken, session: model.selectedSession, tab: tab.id)) {
                Label(tab.title, systemImage: "globe").padding(Design.Space.m).background(Design.panel, in: .rounded(Design.Radius.control))
            }
            .dropDestination(for: BrowserTabDrag.self) { payload, point in
                if payload.count == 1, let item = payload.first, model.bringHere(item) { return true }
                guard payload.count == 1, let item = payload.first, model.ownsDrag(item), !item.fromAddress, cardWidth > 0 else { return false }
                let leadingDistance = BrowserTabAxis.offset(Double(point.x), maximum: Double(cardWidth), rtl: direction == .rightToLeft)
                return model.moveTab(item.tab, beside: tab.id, after: leadingDistance > Double(cardWidth) / 2)
            } isTargeted: { target = $0 }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { cardWidth = $0 }
            .accessibilityAction(named: "Close") { model.closeTab(tab.id) }
    }

    private var title: some View {
        let page = model.page(tab.id)
        return HStack(spacing: Design.Space.s) {
            SiteIcon(icons: model.icons, address: tab.address, title: tab.title, size: 18)
            if page.audible || page.muted { Image(systemName: page.muted ? "speaker.slash.fill" : "speaker.wave.2.fill").font(.caption).foregroundStyle(page.muted ? Color.secondary : Design.accent).accessibilityLabel(page.muted ? "Muted" : "Playing sound") }
            if tab.isPinned { Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.secondary).accessibilityLabel("Pinned") }
            Text(tab.title).font(.subheadline.weight(.semibold)).lineLimit(1)
            Spacer(minLength: 0)
            Menu { BrowserTabActions(model: model, tab: tab, newGroup: newGroup) } label: {
                Image(systemName: "ellipsis").font(.footnote.weight(.bold)).foregroundStyle(.secondary)
                    .frame(width: 40, height: 40).contentShape(Rectangle())
            }
            .accessibilityLabel("Actions for \(tab.title)").accessibilityIdentifier("overview.actions")
            if !tab.isPinned {
                Button { model.closeTab(tab.id) } label: {
                    Image(systemName: "xmark").font(.caption.weight(.bold)).foregroundStyle(.secondary)
                        .frame(width: 40, height: 40).contentShape(Rectangle())
                }
                .accessibilityLabel("Close \(tab.title)").accessibilityIdentifier("overview.close")
            }
        }
        .buttonStyle(.press)
        .padding(.leading, Design.Space.m).dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }

    private var picture: some View {
        Button(action: open) {
            TabPicture(model: model, snapshots: snapshots, tab: tab, full: false)
                .opacity(hidden ? 0 : 1)
                .contentShape(Rectangle())
        }
        .buttonStyle(.pressCard)
        .accessibilityLabel(tab.title)
        .accessibilityHint("Opens the tab")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("overview.card")
    }
}
