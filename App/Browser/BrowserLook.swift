import SwiftUI
import UIKit
import FileManagerCore

// What the browser's screens share: the color of what is open, the plate behind the bars, rows of websites.

extension BrowserModel {
    /// The browser is gray, so that websites and what is active stand out. Sessions differ by their sign and name (`sessionMark`).
    var tint: Color { Design.Topic.calm.color }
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
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.colorSchemeContrast) private var contrast
    var body: some View {
        // Whole behind the clock, where no page lies; below it the page shines through, for the glass of the tabs.
        let through = solid || contrast == .increased ? 1 : 0.5
        BrowserBarPlate(tint: tint)
            .mask(alignment: .top) {
                VStack(spacing: 0) {
                    Color.black.frame(height: top)
                    LinearGradient(colors: [.black, .black.opacity(through)], startPoint: .top, endPoint: .bottom).frame(height: 14)
                    Color.black.opacity(through)
                }
            }
            .background { if through < 1 { Rectangle().fill(.ultraThinMaterial).padding(.top, top) } }
            .frame(height: top + height * bars.visibility).offset(y: -top).allowsHitTesting(false)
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
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pressed = false

    var body: some View {
        // Keep the real button for keyboard and accessibility activation. Only the
        // separate UIKit overlay receives a finger; the Button's own physical tap
        // recognizer must not compete with the hold.
        Button(action: tap) {
            content
                .scaleEffect(pressed && !reduceMotion ? 0.9 : 1)
                .opacity(pressed ? 0.65 : 1)
                .animation(pressed ? .easeOut(duration: 0.08) : Design.Motion.quick, value: pressed)
        }
        .allowsHitTesting(false)
        .overlay {
            HoldButtonTouch(enabled: enabled, pressed: { pressed = $0 }, tap: tap, hold: hold)
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .ignore).accessibilityAddTraits(.isButton)
        .accessibilityLabel(label).accessibilityHint(hint)
        .accessibilityAction { if enabled { tap() } }
        .accessibilityAction(named: Text(hint)) { if enabled { hold() } }
    }
}

/// Only this surface tracks physical touches. A delayed main-thread timer must
/// never turn a genuine hold into a tap: classify the release by the touch's
/// monotonic timestamps too. Mark delivery before changing the surrounding view.
private struct HoldButtonTouch: UIViewRepresentable {
    let enabled: Bool
    let pressed: (Bool) -> Void
    let tap: () -> Void
    let hold: () -> Void

    func makeUIView(context: Context) -> TouchArea {
        let view = TouchArea()
        view.isAccessibilityElement = false
        view.accessibilityElementsHidden = true
        updateUIView(view, context: context)
        return view
    }

    func updateUIView(_ view: TouchArea, context: Context) {
        view.pressed = pressed
        view.tap = tap
        view.hold = hold
        if !enabled { view.cancelTouch() }
        view.isUserInteractionEnabled = enabled
    }

    static func dismantleUIView(_ view: TouchArea, coordinator: ()) {
        view.cancelTouch(reportPress: false)
    }

    final class TouchArea: UIView {
        private static let holdDuration: TimeInterval = 0.4
        private static let maxMovement: CGFloat = 8
        var pressed: (Bool) -> Void = { _ in }
        var tap: () -> Void = {}
        var hold: () -> Void = {}
        private var touch: UITouch?
        private var origin = CGPoint.zero
        private var beganAt: TimeInterval = 0
        private var delivered = false
        private var pending: Task<Void, Never>?

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard isUserInteractionEnabled, touch == nil, let first = touches.first else { return }
            touch = first
            origin = first.location(in: self)
            beganAt = first.timestamp
            delivered = false
            pressed(true)
            pending = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
                guard !Task.isCancelled else { return }
                self?.holdDeadlineReached()
            }
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let touch, touches.contains(touch) else { return }
            if !insideTarget(touch) { cancelTouch() }
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let touch, touches.contains(touch) else { return }
            if !delivered && insideTarget(touch) {
                if touch.timestamp - beganAt >= Self.holdDuration { deliverHold() }
                else {
                    delivered = true
                    pending?.cancel()
                    pending = nil
                    pressed(false)
                    tap()
                }
            }
            cancelTouch()
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            if let touch, touches.contains(touch) { cancelTouch() }
        }

        private func insideTarget(_ touch: UITouch) -> Bool {
            let point = touch.location(in: self)
            return bounds.contains(point) && hypot(point.x - origin.x, point.y - origin.y) <= Self.maxMovement
        }

        private func holdDeadlineReached() {
            guard let touch, touch.phase != .ended, touch.phase != .cancelled else { return }
            guard insideTarget(touch) else { cancelTouch(); return }
            deliverHold()
        }

        private func deliverHold() {
            guard isUserInteractionEnabled, touch != nil, !delivered else { return }
            // The callback can open the overview and dismantle the overlay now.
            // Lifting afterward must not fire a second action.
            delivered = true
            pending?.cancel()
            pending = nil
            pressed(false)
            Haptics.lift()
            hold()
        }

        func cancelTouch(reportPress: Bool = true) {
            let clearPress = touch != nil && !delivered
            pending?.cancel()
            pending = nil
            touch = nil
            delivered = false
            if clearPress && reportPress { pressed(false) }
        }
    }
}
