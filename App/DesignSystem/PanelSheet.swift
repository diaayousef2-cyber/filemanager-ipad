import SwiftUI

/// The confirming button of a panel: always the last thing at the right edge, search and everything else left of it.
/// What adds, saves or chooses is a round check mark (VoiceOver says the title); what deletes, moves or copies keeps its word.
struct PanelAction {
    var title: String
    var destructive = false
    var enabled = true
    /// Shows a spinner in place of the title; the panel cannot be swiped away meanwhile.
    var busy = false
    var id: String? = nil
    let action: () -> Void
    /// The check mark says enough.
    var marked: Bool { !destructive && Self.checked.contains(String(title.prefix { $0 != " " })) }
    private static let checked: Set<String> = ["Add", "Save", "Set", "Create", "Choose", "Rename", "Continue", "Done", "Use"]

    init(_ title: String, destructive: Bool = false, enabled: Bool = true, busy: Bool = false, id: String? = nil, action: @escaping () -> Void) {
        self.title = title; self.destructive = destructive; self.enabled = enabled; self.busy = busy; self.id = id; self.action = action
    }
}

/// How a panel is left without confirming.
enum PanelClose {
    /// Looking only: × at the leading edge.
    case close
    /// Changes took effect as they were made: a check mark at the trailing edge.
    case done
    /// Something was going to happen: × that says Cancel, with a confirming action across from it.
    case cancel
    case none
    var title: String { switch self { case .close: "Close"; case .done: "Done"; case .cancel: "Cancel"; case .none: "" } }
}

enum PanelSize {
    /// A few controls. Half height, can be pulled up.
    case small
    /// The usual list or form.
    case standard
    /// A tool that needs the height.
    case large
    /// As big as the window allows: editors with a preview.
    case page
    /// Inside `.popover`; also right when the popover becomes a sheet in a narrow window.
    case popover
}

/// The frame of every sheet and popover: an inline title, the ways out, sizes, and a question before unsaved
/// changes are thrown away. Has no lock and no browser button: the window's corners stay in view around it
/// (and are kept free where a narrow window makes the panel reach them).
/// Add more bar items with `.toolbar` on the content; push screens with `NavigationLink` and `appNavigationTitle`.
struct PanelSheet<Content: View>: View {
    private let title: String
    private let size: PanelSize
    private let close: PanelClose
    private let closeID: String?
    private let unsaved: Bool
    private let confirm: PanelAction?
    private let onClose: (() -> Void)?
    private let content: Content
    @State private var id = UUID()
    @State private var asking = false
    @State private var leaving = false
    /// What waits for the answer to "Discard your changes?"; nil when only this panel closes.
    @State private var afterDiscard: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.corners) private var corners

    /// - Parameters:
    ///   - unsaved: closing asks first, and swiping down is off.
    ///   - onClose: runs instead of dismissing, for panels driven by their own state.
    init(_ title: String, size: PanelSize = .standard, close: PanelClose = .done, closeID: String? = nil, unsaved: Bool = false,
         confirm: PanelAction? = nil, onClose: (() -> Void)? = nil, @ViewBuilder content: () -> Content) {
        self.title = title; self.size = size; self.close = close; self.closeID = closeID; self.unsaved = unsaved
        self.confirm = confirm; self.onClose = onClose; self.content = content()
    }

    var body: some View {
        NavigationStack {
            content
                .appNavigationTitle(title, showsLast: close == .done || confirm != nil) { last } items: { closing }
                .navigationBarTitleDisplayMode(.inline)
        }
        .leavesOnEscape(enabled: confirm?.busy != true || close == .cancel, tryToLeave)
        .environment(\.insidePanel, true)
        .environment(\.onPage, false)
        // To the edge of the panel, also while the keyboard comes and goes and where a page ends early.
        .presentationBackground { PageBackground() }
        .interactiveDismissDisabled(unsaved || confirm?.busy == true)
        .alert("Discard your changes?", isPresented: $asking) {
            Button("Discard Changes", role: .destructive) { if let next = afterDiscard { afterDiscard = nil; next() } else { leave() } }
            Button("Keep Editing", role: .cancel) { afterDiscard = nil }
        }
        .onAppear { corners.panels.opened(.init(id: id, unsaved: unsaved, ask: { next in afterDiscard = next; asking = true }, leave: leave)) }
        .onDisappear { corners.panels.closed(id) }
        .onChange(of: unsaved) { _, now in corners.panels.changed(id, unsaved: now) }
        .modifier(PanelFrame(size: size))
    }

    /// Once: a second call while the panel goes (Escape pressed again, or heard in two places) can leave it standing empty.
    private func leave() {
        guard !leaving else { return }
        leaving = true
        if let onClose { onClose() } else { dismiss() }
        // Still here a moment later (its owner had a question first): it may be left again.
        Task { try? await Task.sleep(for: .seconds(1)); leaving = false }
    }
    private func tryToLeave() { if unsaved { asking = true } else { leave() } }

    @ToolbarContentBuilder private var closing: some ToolbarContent {
        if close != .none, close != .done {
            ToolbarItem(placement: .topBarLeading) {
                Button(action: tryToLeave) { Label(close.title, systemImage: "xmark") }.labelStyle(.iconOnly)
                    .disabled(confirm?.busy == true && close != .cancel)
                    .accessibilityIdentifier(closeID ?? "panel." + close.title.lowercased())
            }
        }
    }
    /// Done, or what confirms.
    @ViewBuilder private var last: some View {
        if close == .done {
            DoneButton(action: tryToLeave).keyboardShortcut(.defaultAction).disabled(confirm?.busy == true)
                .accessibilityIdentifier(closeID ?? "panel.done")
        }
        if let confirm {
            Button(action: confirm.action) {
                if confirm.busy { ProgressRing(size: 20) }
                else if confirm.marked { Image(systemName: "checkmark") }
                else { Text(confirm.title) }
            }
            .fontWeight(.semibold)
            .modifier(LastLook(round: confirm.marked, tint: confirm.destructive ? Design.danger : Design.accent))
            .disabled(!confirm.enabled || confirm.busy)
            .keyboardShortcut(.return, modifiers: .command)
            .accessibilityLabel(confirm.busy ? confirm.title + ", working" : confirm.title)
            .accessibilityIdentifier(confirm.id ?? "panel.confirm")
        }
    }
}

extension View {
    /// After `.searchable` on a page whose bar ends with Done, Close or a confirming button: the field stands left of it.
    /// Left to itself the system puts the field last, right of the button.
    func searchBeforeDone() -> some View { toolbar { DefaultToolbarItem(kind: .search, placement: .topBarTrailing) } }
}

/// Done, the last button of a bar: what was going on ends and everything stays as it is. The same round check mark on
/// panels, viewers and pages in select mode.
struct DoneButton: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) { Label("Done", systemImage: "checkmark") }
            .labelStyle(.iconOnly).fontWeight(.semibold).modifier(LastLook(round: true, tint: Design.accent))
    }
}

/// The last button of a bar: a round accent button with a check mark, or a word. Beside the lock it is drawn by the app, as large
/// as the lock: the bar styles only buttons that have a place to themselves.
private struct LastLook: ViewModifier {
    let round: Bool
    let tint: Color
    @Environment(\.besideCorner) private var besideCorner
    func body(content: Content) -> some View {
        if besideCorner { content.buttonStyle(BesideLock(round: round, tint: tint)) }
        else if round { content.buttonStyle(.glassProminent).buttonBorderShape(.circle).tint(tint) }
        else { content.tint(tint) }
    }
}
private struct BesideLock: ButtonStyle {
    let round: Bool
    let tint: Color
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(round ? Design.Typography.icon : .body.weight(.semibold)).lineLimit(1)
            .foregroundStyle(round ? Design.onAccent : tint)
            .padding(.horizontal, round ? 0 : Design.Space.l)
            .frame(minWidth: Design.Size.touch, minHeight: Design.Size.touch)
            .floatingGlass(round ? .tinted(tint) : .regular, interactive: true)
            .contentShape(Capsule()).contentShape(.hoverEffect, Capsule()).hoverEffect(.highlight)
            .opacity(enabled ? (configuration.isPressed ? 0.7 : 1) : 0.4)
            .animation(Design.Motion.fade, value: configuration.isPressed)
    }
}

private struct PanelFrame: ViewModifier {
    let size: PanelSize
    func body(content: Content) -> some View {
        switch size {
        case .small: content.presentationDetents([.medium, .large]).presentationSizing(.form).presentationContentInteraction(.scrolls)
        case .standard: content.presentationDetents([.large]).presentationSizing(.form)
        case .large: content.presentationDetents([.large]).presentationSizing(.form).presentationContentInteraction(.scrolls)
        case .page: content.presentationDetents([.large]).presentationSizing(.page).presentationContentInteraction(.scrolls)
        case .popover:
            content.frame(minWidth: 320, idealWidth: 400, maxWidth: 520, minHeight: 280, idealHeight: 560)
                .presentationDetents([.medium, .large]).presentationCompactAdaptation(.sheet)
        }
    }
}

/// A panel's title row where there is no navigation bar: floating panes and the panels a page keeps open.
struct PanelHeader<Controls: View>: View {
    private let title: String
    private let controls: Controls
    init(_ title: String, @ViewBuilder controls: () -> Controls) { self.title = title; self.controls = controls() }
    var body: some View {
        HStack(spacing: Design.Space.xs) {
            Text(title).font(Design.Typography.panel).lineLimit(1).padding(.leading, Design.Space.s).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            controls
        }
        .buttonStyle(.press)
        .padding(.horizontal, Design.Space.s).padding(.vertical, Design.Space.xs)
        .frame(minHeight: Design.Size.touch)
    }
}
extension PanelHeader where Controls == EmptyView {
    init(_ title: String) { self.init(title) { EmptyView() } }
}
