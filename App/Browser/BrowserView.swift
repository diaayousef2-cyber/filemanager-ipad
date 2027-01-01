import SwiftUI
import WebKit
import FileManagerCore

enum BrowserPanel: String, Identifiable {
    case sessions, bookmarks, history, reading, media, downloads, settings, addBookmark, clearData, images, site, popups
    var id: Self { self }
    /// Opens out of its button; the others are sheets.
    var floating: Bool { self == .media || self == .downloads || self == .site }
}

struct BrowserPanelRequest: Equatable, Identifiable {
    let id = UUID()
    let panel: BrowserPanel
    let owner: BrowserDocumentStamp
    /// When it was put on screen.
    var made = Date()
    var tab: UUID { owner.tab }

    @MainActor func available(in model: BrowserModel) -> Bool {
        guard model.browsingAvailable, owner.model == model.tabDragToken, owner.profile == model.selectedSession, tab == model.selectedTab else { return false }
        switch panel {
        case .site, .images, .addBookmark, .popups: return model.holds(owner)
        // Browser-wide lists can stay open when their page reloads. Detected Media follows the page: opened while a page
        // still loads, it fills in as the page comes.
        default: return true
        }
    }
}

/// The browser: the page edge to edge, its bars over it, the + in its corner, and whatever opens on top. The pages and
/// the movement between them are in `BrowserView+Pages.swift`.
struct BrowserView: View {
    @ObservedObject var model: BrowserModel
    var showFiles: (() -> Void)?
    /// Off while Files beside it have the keyboard's commands.
    var takesKeys = true
    @StateObject var lift = TabLift()
    @State var sheet: BrowserPanelRequest?
    @State var panel: BrowserPanelRequest?
    /// What opens once the panel or sheet on screen is gone (one at a time can be presented).
    @State var queued: BrowserPanelRequest?
    /// Panels and sheets that really came up. UIKit can refuse one, while something else is on its way in or out, and says nothing.
    @State private var onScreen: Set<UUID> = []
    @State var topBarHeight = 0.0
    @State var paneBarHeight = 0.0
    @State var size = CGSize.zero
    /// What the keyboard covers, and how far the page rises for it: only for what is typed on the page itself.
    @State private var keyboard: CGFloat = 0
    @State private var raised: CGFloat = 0
    @State var overview: OverviewRequest?
    @State var dragShare: Double?
    @GestureState var dividing = false
    @State var tabSwipe: TabSwipe?
    @State var groupDraft: TabGroupDraft?
    /// The pane whose address is being edited.
    @State var focusedAddress: UUID?
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Environment(\.layoutDirection) var layoutDirection
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    /// Two pages fit side by side from here on.
    static let roomy: CGFloat = 610

    var body: some View {
        GeometryReader { geometry in browser(geometry) }
            .ignoresSafeArea(.keyboard)
            .modifier(BrowserSurroundings(model: model, colorScheme: colorScheme, showFiles: showFiles))
            .coordinateSpace(name: "browserDrag")
            .background(Design.canvas)
            .containerBackground(for: .navigation) { BrowserBarPlate(tint: model.tint) }
            .onAppear {
                model.common.front = model
                model.bars.arrive()
                // What the page looked like last, until WebKit draws it again.
                model.land(on: model.selectedTab, returning: true)
            }
            .toolbar(.hidden, for: .navigationBar)
            .sheet(item: presentationBinding(sheet, value: $sheet), onDismiss: showQueued) { request in
                if request.available(in: model) { panelView(request.panel, close: { closeSheet(request.id) }).modifier(seen(request)) }
            }
            .modifier(BrowserChoiceSheets(model: model, enabled: panel == nil, finished: { queued = makeRequest(.downloads) }, dismissed: showQueued))
            // A normal dismissal is event-driven. Two bounded watchdogs only cover the UIKit
            // case where a requested panel never appears or reports its disappearance.
            .onChange(of: onScreen.isEmpty) { _, empty in if empty { showQueued() } }
            .onChange(of: choiceShowing) { _, visible in if !visible { showQueued() } }
            .task(id: queued?.id) {
                guard let id = queued?.id else { return }
                for delay in [Duration.milliseconds(1200), .seconds(2)] {
                    do { try await Task.sleep(for: delay) } catch { return }
                    guard queued?.id == id else { return }
                    dropLost(); showQueued()
                }
            }
            .sheet(item: $groupDraft) { draft in
                TabGroupEditor(model: model, draft: draft) { groupDraft = nil }
            }
            .message("Browser", Binding(get: { covered ? nil : model.error }, set: { if $0 == nil { model.error = nil } }))
            .background { if takesKeys { BrowserKeyCommands(model: model, focusAddress: { focusedAddress = model.selectedTab }, present: present, showOverview: { showOverview() }) } }
            .onChange(of: focusedAddress != nil || panel != nil || sheet != nil || lift.held != nil || barsStay, initial: true) { _, inUse in model.bars.pin(inUse) }
            .onChange(of: lift.held != nil) { _, held in if held { focusedAddress = nil } }
            .onChange(of: model.selectedTab) { _, _ in
                model.stopZapper()
                tabSwipe = nil
                purgeStaleRequests()
                if let focusedAddress, !model.visibleTabs.contains(focusedAddress) { self.focusedAddress = nil }
            }
            .onChange(of: activeDocument) { _, _ in purgeStaleRequests() }
            .onChange(of: model.shieldNotices[model.selectedTab]?.id) { _, id in
                guard id != nil, let notice = model.shieldNotices[model.selectedTab] else { return }
                if case .popups(let count, let site, _) = notice.kind {
                    UIAccessibility.post(notification: .announcement, argument: count == 1 ? "Blocked a pop-up from \(site)" : "Blocked \(count) pop-ups from \(site)")
                }
            }
            .onDisappear {
                queued = nil; panel = nil; sheet = nil; tabSwipe = nil
                lift.cancel(); model.bars.pin(false); model.stopZapper(); model.suspend()
            }
    }

    /// Without a page there is nothing to scroll, and with VoiceOver nothing may hide what leads out of here.
    private var barsStay: Bool {
        let page = model.page(model.selectedTab)
        return voiceOver || model.usesStartPage || page.error != nil || page.blocked != nil
    }

    private func browser(_ geometry: GeometryProxy) -> some View {
        let width = geometry.size.width, bounds = geometry.frame(in: .global)
        let split = width >= Self.roomy ? model.split : nil
        let style: BrowserPageBar.Style = split != nil ? .split : width < 400 ? .narrow : width < 570 ? .compact : .wide
        let inset = topBarHeight + (split == nil ? 0 : paneBarHeight)
        let dropArea = width >= Self.roomy ? CGRect(x: bounds.minX, y: bounds.minY + inset, width: bounds.width, height: max(0, bounds.height - inset)) : CGRect.zero
        return ZStack(alignment: .top) {
            pageArea(split, width: width, inset: inset).padding(.bottom, raised)
                .modifier(BrowserPromptAlert(model: model, enabled: !covered))
            // One surface behind the clock and the bars, which slide out over it, not over the clock.
            BrowserTopSurface(bars: model.bars, height: topBarHeight, top: geometry.safeAreaInsets.top, tint: model.tint).zIndex(1)
            topBar(split, style: style, inset: inset).frame(maxWidth: .infinity, alignment: .top).modifier(LeavesSelection()).clipShape(BelowTop()).zIndex(2)
            // In front of the bars and not a part of them, but it leaves and returns with them, as the corners do.
            BrowserBarReveal(bars: model.bars, distance: inset, measured: { _ in }) { BrowserNewTabCorner(model: model) { showOverview() } }
                .frame(maxWidth: .infinity, alignment: .top).clipShape(BelowTop()).zIndex(3)
        }
        .background { CornersFollowBars(bars: model.bars, distance: inset, covered: overview != nil) }
        .accessibilityHidden(overview != nil)
        .background { KeyboardProbe(address: focusedAddress, report: covers).accessibilityHidden(true) }
        .background { GeometryReader { BrowserTouchSpaceView(origin: $0.frame(in: .global).origin) }.accessibilityHidden(true) }
        .clipShape(OpenTop(top: geometry.safeAreaInsets.top))
        .overlayPreferenceValue(AddressSuggestionsKey.self) { suggestionList($0) }
        .overlay(alignment: .bottom) { undoOffer.padding(.bottom, Design.Space.l + raised) }
        .overlay {
            TabLiftOverlay(model: model, lift: lift, bounds: bounds) { tab in groupDraft = TabGroupDraft(model, members: [tab]) }
        }
        .overlay {
            if let request = overview {
                TabOverview(model: model, request: request, page: { pageRect($0, share: split?.share ?? 0.5) }) { overview = nil }
                    .safeAreaPadding(.bottom, keyboard)
                    .id(request.id)
                    // It fades by itself and closes when nothing of it shows any more: gone at once, or a quick finger
                    // would still meet it instead of the bars.
                    .transition(.identity)
                    .zIndex(5)
            }
        }
        .onChange(of: inset, initial: true) { _, now in model.bars.height = now }
        .onChange(of: geometry.size, initial: true) { _, now in size = now }
        .onChange(of: dropArea, initial: true) { _, now in lift.dropArea = now }
    }

    /// The page takes its new height at once: laid out anew for every step of a movement, a website would stutter.
    private func covers(_ height: CGFloat, page: CGFloat) {
        if keyboard != height { Design.Motion.run { keyboard = height } }
        guard raised != page else { return }
        var quiet = Transaction(); quiet.disablesAnimations = true
        withTransaction(quiet) { raised = page }
        guard page > 0 else { return }
        let tab = model.selectedTab
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            if raised > 0, model.selectedTab == tab { model.revealField(tab) }
        }
    }

    private func topBar(_ split: BrowserSplit?, style: BrowserPageBar.Style, inset: CGFloat) -> some View {
        BrowserBarReveal(bars: model.bars, distance: inset, measured: { topBarHeight = $0 }) {
            VStack(spacing: 0) {
                BrowserTabStrip(model: model, lift: lift, style: style, context: context)
                if split == nil { paneBar(model.selectedTab, style: style) }
            }
        }
    }

    private func suggestionList(_ suggestions: AddressSuggestions?) -> some View {
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                if let suggestions {
                    let place = proxy[suggestions.bounds]
                    Color.clear.contentShape(Rectangle())
                        .padding(.top, place.maxY)
                        .onTapGesture { focusedAddress = nil }
                        .accessibilityHidden(true)
                        .transition(.letsGo)
                    suggestions.content.frame(width: place.width)
                        .environment(\.suggestionRoom, proxy.size.height - place.maxY - 6 - keyboard - Design.Space.s)
                        .grows(at: CGPoint(x: place.minX, y: place.maxY + 6), from: CGPoint(x: place.midX, y: place.maxY), in: proxy.size, scale: 0.96)
                }
            }
            .motion(Design.Motion.quick, value: suggestions != nil)
        }
    }

    private var choiceShowing: Bool {
        model.saveQuestion != nil || model.streamRequest != nil || model.detection != nil
    }

    /// Something is presented over the browser: questions and errors wait.
    private var covered: Bool {
        sheet != nil || panel != nil || overview != nil || groupDraft != nil || lift.held != nil || choiceShowing
    }

    private var context: BrowserBarContext {
        BrowserBarContext(focusedAddress: $focusedAddress, panel: panel, present: present, dismissPanel: { id in if panel?.id == id { panel = nil } }, content: popover,
                          showOverview: { showOverview() }, pullOverview: pullOverview, hold: { lift.handle($0, model: model) }, swipeTabs: swipeTabs)
    }

    @ViewBuilder func paneBar(_ tab: UUID, style: BrowserPageBar.Style) -> some View {
        // A suspended draft still needs an address bar and a way out. Rendering the controls must
        // not start a new WebKit process or imply consent to reload the interrupted document.
        if model.browsingAvailable, model.tab(tab) != nil { BrowserPageBar(model: model, tab: tab, style: style, context: context).id(tab) }
    }

    private var undoOffer: some View {
        VStack(spacing: Design.Space.s) {
            if let reading = model.root.readingList, !reading.removed.isEmpty, sheet == nil, overview == nil { ReadingUndoOffer(reading: reading) }
            if let batch = model.closedBatch, batch.session == model.selectedSession, overview == nil {
                HStack(spacing: Design.Space.m) {
                    SymbolTile(symbol: "square.on.square.dashed", tint: model.tint)
                    RollingText("Closed " + Format.count(batch.tabs.count, "Tab"), value: Double(batch.tabs.count)).font(.subheadline.weight(.medium))
                    Button("Undo") { Design.Motion.run { model.undoClose() } }.rowAction().accessibilityIdentifier("browser.undoClose")
                }
                .padding(.leading, Design.Space.m).padding(.trailing, Design.Space.s).padding(.vertical, Design.Space.xs)
                .floatingGlass()
                .id(batch.id)
                .arrives(y: 40, scale: 0.94, anchor: .bottom)
            }
        }
        .motion(value: model.closedBatch?.id)
        .motion(Design.Motion.fade, value: overview == nil)
    }

    // MARK: Panels

    private var activeDocument: BrowserDocumentStamp? {
        guard panel != nil || queued != nil || sheet != nil else { return nil }
        return model.documentStamp(for: model.selectedTab)
    }

    /// Ignore late dismissals of an earlier instance (including reopening the very same panel).
    private func presentationBinding<T: Identifiable>(_ current: T?, value: Binding<T?>) -> Binding<T?> {
        Binding(get: { value.wrappedValue }, set: { requested in
            if requested == nil, let id = current?.id, value.wrappedValue?.id == id { value.wrappedValue = nil }
        })
    }

    private func makeRequest(_ destination: BrowserPanel) -> BrowserPanelRequest? {
        model.documentStamp(for: model.selectedTab).map { BrowserPanelRequest(panel: destination, owner: $0) }
    }

    private func purgeStaleRequests() {
        if let queued, !queued.available(in: model) { self.queued = nil }
        if let sheet, !sheet.available(in: model) { self.sheet = nil }
        if let panel, !panel.available(in: model) { self.panel = nil }
    }

    func present(_ destination: BrowserPanel) {
        guard let request = makeRequest(destination) else { return }
        focusedAddress = nil; model.error = nil
        if dropLost() {
            // A moment without any, so that the new one is taken for a new one.
            queued = request
            Task { @MainActor in try? await Task.sleep(for: .milliseconds(80)); showQueued() }
            return
        }
        if let opened = panel ?? sheet {
            guard opened.panel != destination || !opened.available(in: model) else { return }
            queued = request; panel = nil; sheet = nil
        } else if queued != nil || model.saveQuestion != nil || model.streamRequest != nil || model.detection != nil { queued = request }
        else { show(request) }
    }

    /// Forgets a panel that was asked for a while ago and never came up: it would keep every other from opening.
    @discardableResult private func dropLost() -> Bool {
        func lost(_ request: BrowserPanelRequest?) -> Bool { request.map { !onScreen.contains($0.id) && Date().timeIntervalSince($0.made) > 1 } ?? false }
        let gone = lost(panel) || lost(sheet)
        if lost(panel) { panel = nil }
        if lost(sheet) { sheet = nil }
        return gone
    }
    private func seen(_ request: BrowserPanelRequest) -> PanelSeen {
        PanelSeen { shown in if shown { onScreen.insert(request.id) } else { onScreen.remove(request.id) } }
    }

    private func show(_ request: BrowserPanelRequest) {
        guard request.available(in: model) else { return }
        if request.panel == .media { model.scanMedia() }
        var request = request; request.made = Date()
        if request.panel.floating { panel = request } else { sheet = request }
    }

    private func showQueued() {
        // Asked for while the last one is still leaving, a panel is refused by UIKit and never comes: its leaving calls
        // this again. (If UIKit never says so, the final watchdog releases the stale presentation after three seconds.)
        guard onScreen.isEmpty || queued.map({ Date().timeIntervalSince($0.made) > 3 }) == true else { return }
        guard let next = queued, panel == nil, sheet == nil, model.saveQuestion == nil, model.streamRequest == nil, model.detection == nil else { return }
        queued = nil; show(next)
    }

    /// A floating panel's content, with the sheets that can open over it.
    private func popover(_ request: BrowserPanelRequest) -> AnyView {
        guard request.available(in: model) else { return AnyView(EmptyView()) }
        return AnyView(panelView(request.panel, close: { if panel?.id == request.id { panel = nil } })
            .modifier(BrowserChoiceSheets(model: model, enabled: panel?.id == request.id, finished: {
                if request.available(in: model) { queued = makeRequest(.downloads) }
            }, dismissed: {
                guard panel?.id == request.id, let next = queued else { return }
                if next.panel == request.panel { queued = nil } else { panel = nil }
            }))
            .modifier(seen(request))
            .onDisappear(perform: showQueued))
    }

    /// The address is pulled up: the overview comes along with the finger.
    private func pullOverview(_ phase: OverviewPullPhase) {
        let running = overview?.pull.flatMap { $0.outcome == nil ? $0 : nil }
        switch phase {
        case .moved(let progress):
            if let running { running.move(to: progress) }
            else if progress > 0, overview == nil { showOverview(pull: OverviewPull(progress)) }
        case .ended(let velocity): running?.end(velocity: velocity)
        case .cancelled: running?.cancel()
        }
    }

    private func showOverview(pull: OverviewPull? = nil) {
        guard overview == nil else { return }
        focusedAddress = nil
        queued = nil; panel = nil; tabSwipe = nil; lift.cancel()
        let picture = model.captureNow(model.selectedTab)
        for id in model.visibleTabs where id != model.selectedTab { model.captureNow(id) }
        overview = OverviewRequest(tab: model.selectedTab, picture: picture, pull: pull)
    }

    @ViewBuilder private func panelView(_ panel: BrowserPanel, close: @escaping () -> Void) -> some View {
        switch panel {
        case .sessions: BrowserSessionsPanel(model: model, close: close)
        case .bookmarks: BrowserBookmarksPanel(model: model, close: close)
        case .history: BrowserHistoryPanel(model: model, close: close)
        case .reading: ReadingListPanel(model: model, reading: model.reading, close: close)
        case .settings: BrowserSettingsPanel(model: model, close: close)
        case .addBookmark: BookmarkEditor(model: model, existing: model.bookmark(for: model.selectedTab), close: close)
        case .clearData: BrowsingDataView(model: model, close: close)
        case .images: PageImagesPanel(model: model, close: close) { present(.downloads) }
        case .media: BrowserMediaPanel(model: model, close: close, showDownloads: { if model.saveQuestion == nil { present(.downloads) } })
        case .downloads:
            if let center = model.downloads { DownloadsView(center: center, browser: model) }
        case .site: BrowserSitePanel(model: model, close: close)
        case .popups: PanelSheet("Pop-up Manager", size: .large, onClose: close) { PopupManager(model: model, titled: false) }
        }
    }

    private func closeSheet(_ id: UUID) {
        guard sheet?.id == id else { return }
        model.error = nil; sheet = nil
    }
}

/// Tells whether a panel really came up.
private struct PanelSeen: ViewModifier {
    let report: (Bool) -> Void
    func body(content: Content) -> some View { content.onAppear { report(true) }.onDisappear { report(false) } }
}

/// The quality picker and Advanced Detection. They open over a panel that is showing, or over the browser.
private struct BrowserChoiceSheets: ViewModifier {
    let model: BrowserModel
    let enabled: Bool
    /// A download was started: the list of downloads is next.
    var finished: () -> Void
    var dismissed: () -> Void
    @ViewBuilder func body(content: Content) -> some View {
        if let center = model.downloads { content.modifier(DownloadChoiceSheets(browser: model, center: center, enabled: enabled, finished: finished, dismissed: dismissed)) }
        else { content }
    }
}

/// The tab overview as it was asked for, with the page it grows out of.
struct OverviewRequest: Identifiable {
    let id = UUID()
    let tab: UUID
    let picture: UIImage?
    /// A finger brings it, until it lets go.
    var pull: OverviewPull?
}

/// What the browser keeps in step with outside its own layout: the iPad's dark mode, the translation
/// sessions, and leaving for the files once the last tab is closed.
private struct BrowserSurroundings: ViewModifier {
    @ObservedObject var model: BrowserModel
    let colorScheme: ColorScheme
    let showFiles: (() -> Void)?

    func body(content: Content) -> some View {
        content
            .onChange(of: colorScheme, initial: true) { _, scheme in model.setSystemDark(scheme == .dark) }
            .background { PageTranslationHost(translator: model.translator) }
            .onChange(of: model.lastTabClosed) { _, _ in showFiles?() }
    }
}
