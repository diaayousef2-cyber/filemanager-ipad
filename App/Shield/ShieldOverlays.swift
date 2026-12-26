import SwiftUI
import FileManagerCore

/// What the shield just did, over the top of the page, with the obvious follow-up actions.
struct ShieldBanner: View {
    let model: BrowserModel
    let notice: ShieldNotice

    var body: some View {
        // One line where everything fits; otherwise the actions go below the words.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Design.Space.m) { words; Spacer(minLength: 0); actions; dismiss }
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: Design.Space.m) { words; Spacer(minLength: 0); dismiss }
                FlowLayout { actions }.padding(.bottom, Design.Space.xs)
            }
        }
        .padding(.leading, Design.Space.m).padding(.trailing, Design.Space.xs).padding(.vertical, Design.Space.xs)
        .frame(maxWidth: Design.Size.column)
        .floatingGlass(in: .rounded(Design.Radius.panel))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("shield.banner")
    }
    @ViewBuilder private var words: some View {
        SymbolTile(symbol: symbol, tint: Design.Topic.calm.color, filled: true)
        Text(text).font(.subheadline.weight(.medium)).lineLimit(3).multilineTextAlignment(.leading).contentTransition(.numericText()).motion(Design.Motion.quick, value: text)
    }
    private var dismiss: some View { IconButton("Dismiss", symbol: "xmark", tint: .secondary, action: model.dismissShieldNotice) }

    private var symbol: String {
        switch notice.kind {
        case .popups: "macwindow.badge.plus"
        case .redirect: "arrow.uturn.left.circle"
        case .wall: "theatermasks"
        }
    }

    private var text: String {
        switch notice.kind {
        case .popups(let count, let site, _): count == 1 ? "Blocked a pop-up from \(site)" : "Blocked \(count) pop-ups from \(site)"
        case .redirect(let url): "Stopped a redirect to \(url.host ?? "another site")"
        case .wall(let site, let trying): trying.map { "\(site) asked to disable the ad blocker. Trying \($0.title)…" } ?? "\(site) is asking to disable the ad blocker"
        }
    }

    @ViewBuilder private var actions: some View {
        switch notice.kind {
        case .popups(_, let site, let last):
            if last != nil { Button("Open") { model.openBlockedPopup() }.rowAction().accessibilityIdentifier("shield.banner.open") }
            // A window without an address has no website to remember it for.
            if ShieldScope(key: site) == .site(site) { Button("Always Allow") { model.setPopups(.allow, scope: .site(site)); model.dismissShieldNotice() }.rowAction().accessibilityIdentifier("shield.banner.allow") }
        case .redirect(let url):
            Button("Go There") { model.dismissShieldNotice(); model.navigate(url.absoluteString) }.rowAction()
        case .wall(let site, let trying):
            if trying != nil {
                Button("Keep") { model.keepAntiAdblockMethod(site: site) }.rowAction(prominent: true).accessibilityIdentifier("shield.banner.keepMethod")
                if let next = model.nextAntiAdblockMethod(site: site) { Button("Try \(next.title)") { model.tryAntiAdblockMethod(next, site: site) }.rowAction() }
                Button("Undo") { model.undoAntiAdblockTrial(site: site) }.rowAction()
            } else {
                Button("Remove Wall") { model.removeWall() }.rowAction(prominent: true).accessibilityIdentifier("shield.banner.removeWall")
                wallMenu(site)
            }
        }
    }

    private func wallMenu(_ site: String) -> some View {
        Menu {
            Button("Always Remove on \(site)", systemImage: "rectangle.on.rectangle.slash") { model.removeWall(always: true) }
            Menu("Try a Method", systemImage: "theatermasks") {
                ForEach(ShieldAntiAdblockMethod.allCases, id: \.self) { method in
                    Button(method.title, systemImage: method.symbol) { model.tryAntiAdblockMethod(method, site: site) }
                }
            }
            Button("Turn Off Ad Blocking on \(site)", systemImage: "rectangle.slash") {
                model.dismissShieldNotice()
                model.changeScope(.site(site)) { $0.ads = false }
            }
        } label: { IconLabel(symbol: "ellipsis") }
            .accessibilityLabel("More options for \(site)")
    }
}

/// The element picker's controls while "Hide Elements" is on.
struct ShieldZapperBar: View {
    @ObservedObject var model: BrowserModel
    let state: ShieldZapper

    var body: some View {
        VStack(alignment: .leading, spacing: Design.Space.s) {
            HStack(spacing: Design.Space.m) {
                SymbolTile(symbol: state.selector == nil ? "hand.tap.fill" : "viewfinder", tint: Design.Topic.calm.color, filled: true)
                VStack(alignment: .leading, spacing: Design.Space.xxs) {
                    Text(state.label ?? "Tap anything on the page to hide it").font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1).contentTransition(.numericText())
                }
                Spacer(minLength: Design.Space.xs)
                Button("Done") { model.stopZapper() }.rowAction(prominent: true)
                    .accessibilityIdentifier("shield.zapper.done")
                    .keyboardShortcut(.cancelAction)
            }
            HStack(spacing: Design.Space.xs) {
                Group {
                    IconButton("Larger", symbol: "arrow.up.left.and.arrow.down.right") { model.zapperCommand("parent") }.accessibilityHint("Selects the element around this one")
                    IconButton("Smaller", symbol: "arrow.down.right.and.arrow.up.left") { model.zapperCommand("child") }
                }
                .disabled(state.selector == nil)
                scope
                Spacer(minLength: 0)
                Button { Haptics.tap(); model.hideZapperSelection() } label: { Label("Hide", systemImage: "eye.slash") }.rowAction(prominent: true)
                    .disabled(state.selector == nil)
                    .accessibilityIdentifier("shield.zapper.hide")
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(Design.Space.m)
        .frame(maxWidth: Design.Size.message)
        .floatingGlass(in: .rounded(Design.Radius.panel))
        .motion(Design.Motion.quick, value: state)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("shield.zapper")
    }

    private var scope: some View {
        Menu {
            Picker("Save For", selection: Binding(get: { state.scope }, set: { model.setZapperScope($0) })) {
                ForEach(model.currentShieldScopes, id: \.self) { scope in Text("This " + scope.kindTitle + " · " + scope.title).tag(scope) }
            }
        } label: { FactChip("On this " + state.scope.kindTitle.lowercased(), symbol: state.scope.symbol, tint: Design.Topic.calm.color).frame(minHeight: Design.Size.touch).contentShape(Rectangle()) }
            .accessibilityLabel("Save hidden elements for \(state.scope.title)")
    }

    private var detail: String {
        var parts: [String] = []
        if state.selector != nil { parts.append(state.matches == 1 ? "1 match on this page" : "\(state.matches) matches on this page") }
        if state.hidden > 0 { parts.append("\(state.hidden) hidden") }
        if parts.isEmpty { parts.append("Hidden elements stay hidden on this \(state.scope.kindTitle.lowercased())") }
        return parts.joined(separator: " · ")
    }
}

/// Shown instead of a page a filter list marks as malware, a scam or an ad server.
struct ShieldBlockedPage: View {
    @ObservedObject var model: BrowserModel
    let tab: UUID
    let url: URL
    var body: some View {
        ScrollView {
            VStack(spacing: Design.Space.l) {
                StatePicture(symbol: "exclamationmark.shield.fill", tint: Design.danger)
                VStack(spacing: Design.Space.s) {
                    Text("Shields Blocked This Page").font(Design.Typography.title).accessibilityAddTraits(.isHeader)
                    FactChip(url.host ?? "This site", symbol: "globe", tint: Design.danger)
                    Text("It is on a filter list of scam, malware or ad sites. Opening it turns off request blocking for this domain; the other shields stay on.")
                        .foregroundStyle(.secondary).frame(maxWidth: 460)
                }
                .multilineTextAlignment(.center)
                Button("Go Back", systemImage: "chevron.backward") { model.goBack(tab) }.primaryAction().disabled(!model.canGoBack(tab))
                Button("Open Anyway", role: .destructive) { model.openBlockedPage(tab, expecting: url) }.rowAction().accessibilityIdentifier("shield.openBlocked")
            }
            .padding(Design.Space.xl).frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .defaultScrollAnchor(.center, for: .alignment)
        .pageBackground(Design.danger)
    }
}
