import SwiftUI
import FileManagerCore

// What the browser's screens share: the color of what is open, the plate behind the bars, rows of websites.

extension BrowserModel {
    /// The browser is gray, so that websites and what is active stand out. Sessions differ by their sign and name (`sessionSymbol`).
    var tint: Color { Design.Topic.calm.color }
    var sessionSymbol: String { incognito ? "eye.slash.fill" : privateLibrary ? "lock.shield.fill" : "person.crop.circle.fill" }
    var sessionName: String { sessions[sessionIndex].name }

    /// Without the "www." nobody reads.
    static func host(_ address: String) -> String { URL(string: address).map(host) ?? address }
    static func host(_ url: URL) -> String {
        let host = url.host ?? url.absoluteString
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
}

/// Behind the browser's bars: one even color, the page's background with a breath of the session's. Not a material:
/// that would take up the website under the bars and leave the strip behind the clock in another color.
struct BrowserBarPlate: View {
    let tint: Color
    @Environment(\.colorSchemeContrast) private var contrast
    var body: some View {
        ZStack {
            Design.canvas
            if contrast != .increased { tint.opacity(0.13) }
        }
        .overlay(alignment: .bottom) { Design.border.frame(height: 0.75) }
        .motion(Design.Motion.progress, value: tint)
        .accessibilityHidden(true)
    }
}
/// That surface from the top edge of the screen to the lower edge of the bars. It stays behind the clock when they go.
struct BrowserTopSurface: View {
    @ObservedObject var bars: BrowserBars
    let height: CGFloat
    /// What the status bar takes.
    let top: CGFloat
    let tint: Color
    var body: some View {
        BrowserBarPlate(tint: tint).frame(height: top + height * bars.visibility).offset(y: -top).allowsHitTesting(false)
    }
}
/// Cuts off only what rises over the upper edge.
struct BelowTop: Shape {
    func path(in rect: CGRect) -> Path { Path(CGRect(x: rect.minX - 100, y: rect.minY, width: rect.width + 200, height: rect.height + 400)) }
}
/// Clips like a window that is open upward by `top`.
struct OpenTop: Shape {
    let top: CGFloat
    func path(in rect: CGRect) -> Path { Path(CGRect(x: rect.minX, y: rect.minY - top, width: rect.width, height: rect.height + top)) }
}

/// A website or page in a list: its icon on a plate, title, address, and what a tap does.
struct SiteRow<Trailing: View>: View {
    let icons: SiteIconCache
    let address: String
    let title: String
    var detail: String?
    private let trailing: Trailing
    init(icons: SiteIconCache, address: String, title: String, detail: String? = nil, @ViewBuilder trailing: () -> Trailing) {
        self.icons = icons; self.address = address; self.title = title; self.detail = detail; self.trailing = trailing()
    }
    var body: some View {
        HStack(spacing: Design.Space.m) {
            SiteBadge(icons: icons, address: address, title: title)
            VStack(alignment: .leading, spacing: Design.Space.xxs) {
                Text(title).font(.subheadline.weight(.medium)).foregroundStyle(Color.primary).lineLimit(1)
                Text(detail ?? BrowserModel.host(address)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            trailing
        }
        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
        .contentShape(Rectangle())
    }
}
extension SiteRow where Trailing == EmptyView {
    init(icons: SiteIconCache, address: String, title: String, detail: String? = nil) { self.init(icons: icons, address: address, title: title, detail: detail) { EmptyView() } }
}
/// The quiet sign at the end of a row that says what a tap does.
struct RowSign: View {
    let symbol: String
    init(_ symbol: String) { self.symbol = symbol }
    var body: some View { Image(systemName: symbol).font(.footnote.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true) }
}

/// A website's icon on a small plate, like the badges of the rest of the app.
struct SiteBadge: View {
    let icons: SiteIconCache
    let address: String
    var title = ""
    @ScaledMetric(relativeTo: .body) private var side: CGFloat = 32
    var body: some View {
        SiteIcon(icons: icons, address: address, title: title, size: side * 0.62)
            .frame(width: side, height: side)
            .background(Design.inset, in: .rounded(side * 0.3))
            .overlay { RoundedRectangle.rounded(side * 0.3).strokeBorder(Design.border, lineWidth: 0.75) }
    }
}

/// An error raised while a browser panel is open; the browser's own alert waits until panels close,
/// and closing a panel clears it, so panels show it themselves.
struct BrowserPanelError: View {
    let model: BrowserModel
    var body: some View {
        if let error = model.error {
            Section { NoticeBanner(error, symbol: "exclamationmark.circle", tone: .warning) { model.error = nil }.accessibilityIdentifier("browser.panelError") }
                .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
        }
    }
}

/// A tap does one thing, holding another: no list in between.
struct HoldButton<Content: View>: View {
    let label: String
    let hint: String
    var tap: () -> Void
    var hold: () -> Void
    @ViewBuilder var content: Content
    /// The finger that lifts after a hold must not also tap.
    @State private var heldAt: Date?

    var body: some View {
        Button {
            if let heldAt, Date().timeIntervalSince(heldAt) < 5 { self.heldAt = nil } else { heldAt = nil; tap() }
        } label: { content }
        .simultaneousGesture(LongPressGesture(minimumDuration: 0.4).onEnded { _ in
            heldAt = Date()
            Haptics.lift()
            hold()
        })
        .accessibilityLabel(label).accessibilityHint(hint)
        .accessibilityAction(named: Text(hint)) { hold() }
    }
}
