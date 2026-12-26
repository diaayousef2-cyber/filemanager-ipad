import SwiftUI
import FileManagerCore

// What everything lies on: a page with light falling on it from above, cards on the page, and a shade deeper
// for what lies on a card.

/// The page: the canvas with a quiet light from above, the same calm one everywhere. Only the background the owner
/// chose, or the color given to the open album, changes it. On a plain background (pure black, dark gray) it is that
/// color and nothing else.
struct PageBackground: View {
    /// What the page is about. Topics show in their icons, not in the page: kept so that pages can go on naming it.
    var tint: Color?
    var body: some View { PageGround().ignoresSafeArea().accessibilityHidden(true) }
}
private struct PageGround: View {
    @Environment(\.pageLight) private var given
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var scheme
    /// The owner's choice for the light look: a very light blue, the color of the folders.
    private static let day = Design.color(FolderTone.blue)
    var body: some View {
        let look = AppearanceStore.shared.background, dark = scheme == .dark, light = look.light ?? given ?? (dark ? Design.Topic.calm.color : Self.day)
        ZStack(alignment: .top) {
            Design.canvas
            if look.lit, contrast != .increased {
                LinearGradient(colors: [light.opacity(dark ? 0.20 : 0.17), light.opacity(dark ? 0.06 : 0.05), light.opacity(0)], startPoint: .top, endPoint: .bottom)
                    .frame(height: 460)
                // The light has a source: brighter toward one corner.
                RadialGradient(colors: [light.opacity(dark ? 0.16 : 0.12), light.opacity(0)], center: UnitPoint(x: 0.82, y: -0.1), startRadius: 0, endRadius: 620)
                    .frame(height: 620)
            }
        }
        .motion(Design.Motion.progress, value: given)
    }
}
private struct PageLightKey: EnvironmentKey { static let defaultValue: Color? = nil }
extension EnvironmentValues {
    /// The color the owner gave the open place (an album); nil: the calm one.
    var pageLight: Color? { get { self[PageLightKey.self] } set { self[PageLightKey.self] = newValue } }
}

/// What scrolls under the bar goes into the page: one fade in exactly the page's own ground, whole at the upper edge of
/// the screen and gone a little under the buttons. It never changes, so there is no line and no band; where only the page
/// lies under it, nobody sees it.
private struct TopFade: View {
    var body: some View {
        GeometryReader { space in
            let bar = space.safeAreaInsets.top
            if bar > 0 {
                PageGround()
                    .mask(alignment: .top) { LinearGradient(stops: Self.stops, startPoint: .top, endPoint: .bottom).frame(height: bar + 12) }
                    .ignoresSafeArea()
            }
        }
        .allowsHitTesting(false).accessibilityHidden(true)
    }
    private static let stops: [Gradient.Stop] = (0...10).map { step in
        let way = Double(step) / 10
        return .init(color: .black.opacity(1 - way * way * (3 - 2 * way)), location: 0.55 + way * 0.45)
    }
}

private struct OnPageKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    /// A part of a page that has its ground already (the tools beside an editor's picture): one of its own would begin its
    /// light anew, with a step between the two.
    var onPage: Bool { get { self[OnPageKey.self] } set { self[OnPageKey.self] = newValue } }
}
private struct PageLaid: ViewModifier {
    let tint: Color?
    @Environment(\.onPage) private var laid
    func body(content: Content) -> some View { content.background { if !laid { PageBackground(tint: tint) } } }
}

private struct NestedKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    /// Inside a card: what lies on it needs another shade to be seen.
    var nested: Bool { get { self[NestedKey.self] } set { self[NestedKey.self] = newValue } }
}

private struct CardSurface: ViewModifier {
    let radius: CGFloat
    let tint: Color?
    @Environment(\.nested) private var nested
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        content
            .background { CardPlate(radius: radius, tint: tint, nested: nested, dark: scheme == .dark) }
            .contentShape(.rounded(radius))
    }
}
private struct CardPlate: View {
    let radius: CGFloat
    let tint: Color?
    let nested: Bool
    let dark: Bool
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        ZStack {
            shape.fill(nested ? Design.inset : Design.panel)
            if let tint { shape.fill(LinearGradient(colors: [tint.opacity(dark ? 0.22 : 0.16), tint.opacity(dark ? 0.09 : 0.07)], startPoint: .topLeading, endPoint: .bottomTrailing)) }
            shape.strokeBorder(Design.border, lineWidth: 0.75)
        }
    }
}

extension View {
    /// The rounded surface of a card, without padding. `tint`: a quiet wash for what is on, active or has a topic.
    func cardSurface(radius: CGFloat = Design.Radius.card, tint: Color? = nil) -> some View { modifier(CardSurface(radius: radius, tint: tint)) }
    /// The one upper edge of every page that scrolls under a bar. `appNavigationTitle` does it. The system's own effect is
    /// off: it drew a hard band under titles that are held at the top.
    func softTop() -> some View { scrollEdgeEffectHidden(true, for: .top).overlay { TopFade() } }
    /// The page every screen lies on.
    func pageBackground(_ tint: Color? = nil) -> some View { modifier(PageLaid(tint: tint)) }
    /// A system list or form on the app's page. Its rows need `Design.panel` behind them: `CardForm` and `CardList` do both.
    func pageSurface(_ tint: Color? = nil) -> some View { scrollContentBackground(.hidden).pageBackground(tint) }
}

/// A `Form` in the app's own colors. Use it instead of `Form`.
struct CardForm<Content: View>: View {
    var tint: Color?
    private let content: Content
    init(tint: Color? = nil, @ViewBuilder content: () -> Content) { self.tint = tint; self.content = content() }
    var body: some View {
        Form { Group { content }.listRowBackground(Design.panel) }
            .pageSurface(tint)
            .environment(\.nested, true)
    }
}
/// A `List` in the app's own colors. Use it instead of `List` with sections.
struct CardList<Content: View>: View {
    var tint: Color?
    private let content: Content
    init(tint: Color? = nil, @ViewBuilder content: () -> Content) { self.tint = tint; self.content = content() }
    var body: some View {
        List { Group { content }.listRowBackground(Design.panel) }
            .pageSurface(tint)
            .environment(\.nested, true)
    }
}

/// A card on the page, with the heading of its topic.
struct Card<Content: View>: View {
    private let title: String?
    private let symbol: String?
    private let tint: Color
    private let wash: Bool
    private let content: Content
    init(_ title: String? = nil, symbol: String? = nil, tint: Color = Design.accent, wash: Bool = false, @ViewBuilder content: () -> Content) {
        self.title = title; self.symbol = symbol; self.tint = tint; self.wash = wash; self.content = content()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: Design.Space.m) {
            if let title { CardHeading(title, symbol: symbol, tint: tint) }
            content.environment(\.nested, true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Design.Space.l)
        .cardSurface(tint: wash ? tint : nil)
    }
}
struct CardHeading: View {
    let title: String
    let symbol: String?
    let tint: Color
    init(_ title: String, symbol: String? = nil, tint: Color = Design.accent) { self.title = title; self.symbol = symbol; self.tint = tint }
    var body: some View {
        HStack(spacing: 7) {
            if let symbol { Image(systemName: symbol).foregroundStyle(tint).accessibilityHidden(true) }
            Text(title).foregroundStyle(.secondary)
        }
        .font(Design.Typography.heading)
        .accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
    }
}

/// A tile that leads somewhere or turns something on: the badge of its topic, what it is, and a fact as a chip.
struct TopicTile: View {
    let title: String
    let symbol: String
    var tint = Design.accent
    var fact: String?
    var detail: String?
    /// Washed in its color: on, active or simply its topic.
    var wash = true
    @Environment(\.dynamicTypeSize) private var type
    var body: some View {
        VStack(alignment: .leading, spacing: Design.Space.m) {
            if let fact, !fact.isEmpty {
                // Side by side when they fit at their real font size; stack before either one truncates.
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: Design.Space.s) {
                        badge; Spacer(minLength: 0); FactChip(fact, tint: tint).fixedSize()
                    }
                    VStack(alignment: .leading, spacing: Design.Space.s) { badge; FactChip(fact, tint: tint) }
                }
            } else { badge }
            VStack(alignment: .leading, spacing: Design.Space.xxs) {
                Text(title).font(.headline).foregroundStyle(Color.primary)
                if let detail { Text(detail).font(.footnote).foregroundStyle(Color.secondary) }
            }
            .lineLimit(type.isAccessibilitySize ? nil : 2)
            .fixedSize(horizontal: false, vertical: true)
            .multilineTextAlignment(.leading)
        }
        .padding(Design.Space.l)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .cardSurface(tint: wash ? tint : nil)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title).accessibilityValue([fact, detail].compactMap { $0 }.joined(separator: ", "))
    }
    private var badge: some View { SymbolTile(symbol: symbol, tint: tint, scale: 1.3) }
}
