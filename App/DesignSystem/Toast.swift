import SwiftUI
import Observation

/// One line about something that just happened, with Undo where it can be taken back.
struct Toast: Identifiable {
    enum Tone {
        case neutral, warning, failure
        var color: Color { switch self { case .neutral: Design.accent; case .warning: Design.warning; case .failure: Design.danger } }
    }
    let id = UUID()
    var text: String
    var symbol = "checkmark.circle.fill"
    var tone = Tone.neutral
    /// Shows a ring in place of the symbol; the toast stays until it is replaced or dismissed.
    var progress: Double?
    var actionTitle: String?
    var action: (@MainActor () -> Void)?
}

/// The toast on screen. The newest replaces the one before it. Observed by `ToastHost` alone, so a toast
/// never redraws the screen beneath it.
@MainActor @Observable final class ToastCenter {
    private(set) var current: Toast?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var held = false

    @discardableResult
    func show(_ toast: Toast) -> UUID {
        held = false
        Design.Motion.run { current = toast }
        UIAccessibility.post(notification: .announcement, argument: toast.text)
        schedule()
        return toast.id
    }
    /// Moves a running toast on: its progress, and its words.
    func update(_ id: UUID, progress: Double, text: String? = nil) {
        guard current?.id == id else { return }
        current?.progress = progress
        if let text { current?.text = text }
    }
    func dismiss(_ id: UUID? = nil) {
        guard let current, id == nil || current.id == id else { return }
        timer?.cancel(); timer = nil
        Design.Motion.run { self.current = nil }
    }
    /// A finger rests on the toast: it waits.
    func hold(_ value: Bool) {
        guard held != value else { return }
        held = value
        if value { timer?.cancel() } else { schedule() }
    }
    private func schedule() {
        timer?.cancel(); timer = nil
        guard let toast = current, toast.progress == nil, !held else { return }
        // Long enough to read; longer with something to tap, and longer still for VoiceOver.
        var seconds = max(toast.action == nil ? 2.6 : 5, 1.2 + Double(toast.text.count) * 0.05)
        if UIAccessibility.isVoiceOverRunning { seconds = max(12, seconds * 2) }
        #if DEBUG
        // The dedicated overlap UI test observes a real album confirmation
        // while tapping Next. Hosted AX snapshots can outlast its reading time.
        // Only that launch and this actual fixture album's add confirmation
        // (including its genuine Undo action, if any) receive extra time.
        if ProcessInfo.processInfo.arguments.contains("--feedback-ui-fixture"),
           toast.symbol == "rectangle.stack.fill", toast.text.hasPrefix("Added "),
           toast.text.contains(WorkspaceDebugFixture.feedbackAlbumName) { seconds = max(seconds, 45) }
        #endif
        timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.dismiss(toast.id)
        }
    }
}

/// Where toasts appear: at the bottom of the window, over everything but sheets. Swipe down or sideways to
/// dismiss; rest a finger on it to keep it. `above` stacks more floating things over the toast (running operations).
struct ToastHost<Above: View>: View {
    private let center: ToastCenter
    private let bottom: CGFloat
    private let above: Above
    init(_ center: ToastCenter, bottom: CGFloat = 20, @ViewBuilder above: () -> Above) {
        self.center = center; self.bottom = bottom; self.above = above()
    }
    var body: some View {
        VStack(spacing: Design.Space.m) {
            above
            if let toast = center.current {
                ToastCapsule(toast: toast, center: center).id(toast.id).arrives(y: 60, scale: 0.94, anchor: .bottom)
            }
        }
        .frame(maxWidth: Design.Size.message)
        .padding(.horizontal, Design.Space.l).padding(.bottom, bottom)
        .motion(value: center.current?.id)
        .motion(value: bottom)
    }
}

private struct ToastCapsule: View {
    let toast: Toast
    let center: ToastCenter
    @State private var pull = CGSize.zero

    var body: some View {
        HStack(spacing: Design.Space.m) {
            if let progress = toast.progress { ProgressRing(value: progress, size: 22) }
            else {
                ToastBadge(symbol: toast.symbol, tint: toast.tone.color)
            }
            Text(toast.text).font(.subheadline.weight(.medium)).lineLimit(3).multilineTextAlignment(.leading)
            if let title = toast.actionTitle, let action = toast.action {
                Button(title) { center.dismiss(toast.id); action() }.rowAction(prominent: true).accessibilityIdentifier("toast.action")
            }
        }
        .padding(.leading, toast.progress == nil ? 9 : 16).padding(.trailing, toast.actionTitle == nil ? 20 : 8).padding(.vertical, toast.actionTitle == nil ? 8 : 4)
        .frame(minHeight: 50)
        .floatingGlass(in: .rounded(26))
        .offset(pull)
        .gesture(
            DragGesture(minimumDistance: 6)
                .onChanged { value in
                    center.hold(true)
                    // Down and sideways follow the finger; upwards it resists.
                    pull = CGSize(width: value.translation.width, height: value.translation.height > 0 ? value.translation.height : Design.Motion.resisted(value.translation.height, limit: 24))
                }
                .onEnded { value in
                    let end = value.predictedEndTranslation
                    if end.height > 60 || abs(end.width) > 140 { center.dismiss(toast.id) }
                    else { Design.Motion.run(Design.Motion.lift) { pull = .zero }; center.hold(false) }
                }
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("toast.capsule")
        .accessibilityAction(named: "Dismiss") { center.dismiss(toast.id) }
    }
}

/// The symbol lands with a small bounce as the toast arrives; a refusal shakes.
private struct ToastBadge: View {
    let symbol: String
    let tint: Color
    @State private var landed = 0
    var body: some View {
        Image(systemName: symbol).font(.callout.weight(.bold)).foregroundStyle(tint)
            .symbolEffect(.bounce, value: landed)
            .frame(width: 34, height: 34).background(tint.opacity(0.18), in: Circle())
            .shake(tint == Design.accent ? 0 : landed)
            .task { do { try await Task.sleep(for: .milliseconds(220)) } catch { return }; landed += 1 }
            .accessibilityHidden(true)
    }
}

/// A notice that stays until it is dealt with: in a list or card (`floating` false), or over a page or picture.
struct NoticeBanner<Actions: View>: View {
    private let text: String
    private let detail: String?
    private let symbol: String
    private let tone: Toast.Tone
    private let floating: Bool
    private let dismiss: (() -> Void)?
    private let actions: Actions

    init(_ text: String, detail: String? = nil, symbol: String = "info.circle.fill", tone: Toast.Tone = .neutral, floating: Bool = false,
         dismiss: (() -> Void)? = nil, @ViewBuilder actions: () -> Actions) {
        self.text = text; self.detail = detail; self.symbol = symbol; self.tone = tone; self.floating = floating; self.dismiss = dismiss; self.actions = actions()
    }
    var body: some View {
        if floating {
            row.padding(.horizontal, Design.Space.l).padding(.vertical, Design.Space.xs).frame(maxWidth: Design.Size.column)
                .floatingGlass(in: .rounded(Design.Radius.panel))
        } else {
            row.padding(.horizontal, Design.Space.m).padding(.vertical, Design.Space.xs)
                .cardSurface(radius: Design.Radius.tile, tint: tone.color)
        }
    }
    private var row: some View {
        HStack(spacing: Design.Space.m) {
            SymbolTile(symbol: symbol, tint: tone.color)
            VStack(alignment: .leading, spacing: Design.Space.xxs) {
                Text(text).font(.subheadline.weight(.medium))
                if let detail { Text(detail).font(.footnote).foregroundStyle(.secondary) }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            actions
            if let dismiss { IconButton("Dismiss", symbol: "xmark", tint: .secondary, action: dismiss) }
        }
        .frame(minHeight: Design.Size.touch)
        .accessibilityElement(children: .contain)
    }
}
extension NoticeBanner where Actions == EmptyView {
    init(_ text: String, detail: String? = nil, symbol: String = "info.circle.fill", tone: Toast.Tone = .neutral, floating: Bool = false, dismiss: (() -> Void)? = nil) {
        self.init(text, detail: detail, symbol: symbol, tone: tone, floating: floating, dismiss: dismiss) { EmptyView() }
    }
}
