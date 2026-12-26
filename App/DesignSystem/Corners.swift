import Combine
import Observation
import SwiftUI
import UIKit
import FileManagerCore

// The two corners the owner reaches for without looking: the browser (in the browser itself, Files) at the
// window's top left, the lock at its top right while it shows the private library. There is exactly one of
// each in every window of the app (`AppModel.corners`). They live in two tiny windows above everything the app shows, sheets and covers
// included, so no screen, transition or sheet ever moves, repeats or covers them.
//
// Every other screen only leaves the place free:
// - `appNavigationTitle` keeps it free in navigation bars (and measures where the bar's own buttons would
//   stand, so the corners line up with them);
// - bars drawn by the app (player, browser, tab overview, editors) are built with `CornerBar`.

/// What the corners show and where they stand, in points of the app's window.
@MainActor @Observable final class Corners {
    enum Place: Equatable { case browser, files }
    /// The two little windows, and the panels open over this window.
    @ObservationIgnored private(set) lazy var windows = CornerWindows(self)
    @ObservationIgnored let panels = PanelRegistry()
    @ObservationIgnored let pages = PageStack()
    private static let scenes = NSMapTable<UIWindowScene, Corners>.weakToWeakObjects()
    fileprivate func belong(to scene: UIWindowScene) { Self.scenes.setObject(self, forKey: scene) }
    /// For UIKit views, which know their window and nothing else.
    fileprivate static func of(_ window: UIWindow) -> Corners? { window.windowScene.flatMap { scenes.object(forKey: $0) } }

    /// Nil on the passcode screen and behind the privacy cover.
    fileprivate(set) var place: Place?
    fileprivate(set) var lock = false
    /// Only the glyphs have faded (a movie without its bars); the lock still takes a tap.
    fileprivate(set) var concealed = false
    /// How far the browser's bars have gone up (points), and how much of them still shows: both corners go and come with them.
    private var barsAway: CGFloat = 0
    private var barsPresence = 1.0
    /// The browser is in front. Everywhere else, also in a player over it, both corners always stand.
    fileprivate(set) var followsBars = false
    var away: CGFloat { followsBars ? barsAway : 0 }
    var presence: Double { followsBars ? barsPresence : 1 }
    func follow(away: CGFloat, presence: Double) {
        guard barsAway != away || barsPresence != presence else { return }
        barsAway = away; barsPresence = presence
    }
    /// They take a touch: not while they leave, and not while they are gone.
    var standing: Bool { presence > 0.95 }
    /// Screens of the system that fill the window and have their own buttons there.
    private(set) var suspensions: Set<UUID> = []

    /// From the window's edges to the middle of each button, for the views that make room: `places` a moment later.
    fileprivate(set) var leading: CGFloat = 38
    fileprivate(set) var trailing: CGFloat = 38
    fileprivate(set) var middle: CGFloat = 51
    /// The one place that decides, from the window's own size and safe area.
    @ObservationIgnored fileprivate var places = CornerPlaces()

    static let size = Design.Size.touch

    func suspend(_ id: UUID) { suspensions.insert(id) }
    func resume(_ id: UUID) { suspensions.remove(id) }

    /// The rooms a bar with this frame (in the window) leaves free so that nothing of it lies under a corner.
    func room(in frame: CGRect, window: CGSize) -> CornerRoom {
        CornerRoom.of(bar: frame, window: window, leading: place == nil ? nil : leading, trailing: lock ? trailing : nil, middle: middle)
    }
    /// The place of a bar's own outermost buttons, once the bar has settled across the whole window.
    fileprivate func measured(leading: CGFloat?, trailing: CGFloat?, middle: CGFloat, width: CGFloat) {
        places.measured(leading: leading.map(Double.init), trailing: trailing.map(Double.init), middle: middle, width: width)
        windows.arrange()
    }
}

// MARK: The two windows

/// Owns the corners for the life of a window. `follow` once at its root, outside anything rebuilt when the library locks.
@MainActor final class CornerWindows {
    private unowned let corners: Corners
    fileprivate init(_ corners: Corners) { self.corners = corners }
    private var stageWatch: AnyCancellable?
    private var returning: AnyCancellable?
    private var settleOnReturn: Task<Void, Never>?
    /// Until the window has told its real size and clock, the buttons wait unseen instead of moving there before one's eyes.
    private var waiting: Task<Void, Never>?
    private var shown = false, dragging = false, library = false, inBrowser = false, covering = false, bare = false
    private weak var model: AppModel?
    private weak var host: UIWindow?
    private var windows: [CornerWindow] = []
    private var telling = false
    private var hostWatch: NSKeyValueObservation?

    func follow(_ model: AppModel, in host: UIWindow) {
        if self.host !== host {
            self.host = host
            returning = nil; settleOnReturn?.cancel()
            windows.forEach { $0.isHidden = true }
            windows = []
            // LiveContainer can move the whole window without giving it another size.
            hostWatch = host.layer.observe(\.position) { [weak self] _, _ in
                guard Thread.isMainThread else { return }
                MainActor.assumeIsolated { self?.arrange() }
            }
            if let scene = host.windowScene {
                corners.belong(to: scene)
                // The size and the clock may have changed while the app was away; once more when everything has settled.
                returning = NotificationCenter.default.publisher(for: UIScene.didActivateNotification, object: scene)
                    .receive(on: DispatchQueue.main)
                    .sink { [weak self, weak host] _ in
                        guard let self, let host, self.host === host else { return }
                        self.arrange()
                        self.settleOnReturn?.cancel()
                        self.settleOnReturn = Task { [weak self, weak host] in
                            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
                            if let self, let host, self.host === host { self.arrange() }
                        }
                    }
                windows = [CornerWindow(scene: scene, corners: corners, side: .leading, action: { [weak self] in self?.browse() }),
                           CornerWindow(scene: scene, corners: corners, side: .trailing, action: { [weak self] in self?.model?.lockFromCorner() })]
                appear(in: host)
            }
        }
        if self.model !== model {
            self.model = model
            let stage = model.stage
            stageWatch = stage.$state.map { $0.covering }.removeDuplicates()
                .combineLatest(stage.live.$controlsVisible.removeDuplicates())
                .sink { [weak self] covering, controls in
                    self?.covering = covering; self?.bare = covering && !controls
                    self?.show()
                }
            watch(model)
        }
        arrange()
    }

    /// At launch a window first says that nothing lies above it, and is told of the clock a little later.
    private func appear(in host: UIWindow) {
        waiting?.cancel()
        for window in windows { window.alpha = 0 }
        waiting = Task { [weak self, weak host] in
            var last = CGFloat(-1), same = 0
            for _ in 0..<20 where same < 2 {
                do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
                guard let self, let host, self.host === host else { return }
                self.arrange()
                let top = StatusBarClearance.clock(in: host)
                same = top > 0 && top == last && host.windowScene?.activationState == .foregroundActive ? same + 1 : 0
                last = top
            }
            guard let self, !Task.isCancelled else { return }
            self.waiting = nil
            self.arrange()
            Design.Motion.animate(.move) { for window in self.windows { window.alpha = 1 } }
        }
    }

    /// Reads what the corners depend on, and again whenever one of those changes.
    private func watch(_ model: AppModel) {
        guard self.model === model else { return }
        withObservationTracking {
            shown = !model.unlockPrompt && !model.obscured
            library = model.inVault
            inBrowser = model.destination == .browser && model.opened == nil
            // A drag over a corner belongs to the bar beneath it.
            dragging = !model.draggedEntries.isEmpty
        } onChange: { [weak self, weak model] in
            Task { @MainActor [weak self, weak model] in if let model { self?.watch(model) } }
        }
        show()
    }
    private func show() {
        let place: Corners.Place? = !shown ? nil : inBrowser && !covering ? .files : .browser
        if corners.place != place { corners.place = place }
        if corners.lock != (shown && library) { corners.lock = shown && library }
        if corners.concealed != bare { corners.concealed = bare }
        if corners.followsBars != (inBrowser && !covering) { corners.followsBars = inBrowser && !covering }
        arrange()
    }

    /// Stands the windows at their corners. Called whenever the window's size, place or safe area changes.
    func arrange() {
        guard let host, host.bounds.width > 0 else { return }
        // While the app is not in front, iPadOS lays it out for other sizes and without the clock.
        if host.windowScene?.activationState == .foregroundActive || !corners.places.known {
            let room = host.edgeInsets(for: .safeArea(cornerAdaptation: .horizontal)), leftToRight = host.effectiveUserInterfaceLayoutDirection == .leftToRight
            corners.places.fit(width: host.bounds.width, top: StatusBarClearance.clock(in: host), leading: leftToRight ? room.left : room.right, trailing: leftToRight ? room.right : room.left)
        }
        for window in windows {
            let leading = window.side == .leading
            let centre = corners.places.centre(leading: leading, x: host.frame.minX, y: host.frame.minY, width: host.bounds.width,
                                               rightToLeft: host.effectiveUserInterfaceLayoutDirection == .rightToLeft)
            window.stand(at: CGPoint(x: centre.x, y: centre.y), glides: waiting == nil)
            window.overrideUserInterfaceStyle = host.overrideUserInterfaceStyle
            window.tintColor = host.tintColor
            let wanted = leading ? corners.place != nil : corners.lock
            // Hidden windows take no touches; the face fades by itself first.
            window.isUserInteractionEnabled = Self.takesTouch(leading: leading, wanted: wanted, concealed: corners.concealed,
                                                               suspended: !corners.suspensions.isEmpty, dragging: dragging, standing: corners.standing)
            if window.isHidden { window.isHidden = false }
        }
        tell()
    }
    /// When player controls hide, its left corner belongs to the movie. The right lock keeps its
    /// invisible hit region in a private window; a public movie has no invisible corner targets.
    static func takesTouch(leading: Bool, wanted: Bool, concealed: Bool, suspended: Bool, dragging: Bool, standing: Bool) -> Bool {
        wanted && !suspended && !dragging && standing && !(leading && concealed)
    }

    /// Views learn of a new place after the layout that is under way: nothing they read may change during it.
    private func tell() {
        guard !telling, corners.leading != corners.places.leading || corners.trailing != corners.places.trailing || corners.middle != corners.places.middle else { return }
        telling = true
        Task { [weak self, weak corners] in
            self?.telling = false
            guard let corners else { return }
            if corners.leading != corners.places.leading { corners.leading = corners.places.leading }
            if corners.trailing != corners.places.trailing { corners.trailing = corners.places.trailing }
            if corners.middle != corners.places.middle { corners.middle = corners.places.middle }
        }
    }

    private func browse() {
        guard let model, let place = corners.place else { return }
        corners.panels.leaveAll { [weak model] in
            if place == .files { model?.leaveBrowser() } else { model?.openBrowser() }
        }
    }
}

/// Just big enough for its button and the glass around it. Never key: the keyboard and focus stay with the app.
/// Small on purpose: a window as large as the screen would also decide about the status bar.
@MainActor private final class CornerWindow: PinnedWindow {
    let side: HorizontalEdge
    private static let margin: CGFloat = 14

    init(scene: UIWindowScene, corners: Corners, side: HorizontalEdge, action: @escaping () -> Void) {
        self.side = side
        super.init(windowScene: scene)
        windowLevel = UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue + 2)
        backgroundColor = .clear
        let host = UIHostingController(rootView: CornerFace(corners: corners, side: side, action: action))
        host.view.backgroundColor = .clear
        host.safeAreaRegions = []
        rootViewController = host
        autoresizingMask = []
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    override var canBecomeKey: Bool { false }
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { bounds.insetBy(dx: Self.margin, dy: Self.margin).contains(point) }

    func stand(at centre: CGPoint, glides: Bool) {
        let side = Corners.size + Self.margin * 2
        let frame = CGRect(x: centre.x - side / 2, y: centre.y - side / 2, width: side, height: side)
        // A small correction glides; a new window size does not.
        let glides = glides && !isHidden && windowScene?.activationState == .foregroundActive && abs(self.frame.midX - frame.midX) + abs(self.frame.midY - frame.midY) < 40
        pin(at: frame, glides ? { Design.Motion.animate(.move, $0) } : nil)
    }
}

private struct CornerFace: View {
    let corners: Corners
    let side: HorizontalEdge
    let action: () -> Void

    var body: some View {
        let shown = corners.suspensions.isEmpty && (side == .leading ? corners.place != nil : corners.lock)
        let concealed = corners.concealed
        ZStack {
            if shown {
                Button(action: action) {
                    Group {
                        if concealed { IconLabel(symbol: symbol).opacity(0) }
                        else {
                            // One sign gives way to the other as a whole; morphing drew half of each.
                            ZStack { IconLabel(symbol: symbol).id(symbol).transition(.opacity) }.floatingGlass(interactive: true)
                                .motion(Design.Motion.fade, value: symbol).transition(.opacity)
                        }
                    }
                    .frame(width: Corners.size, height: Corners.size).contentShape(Circle())
                }
                .buttonStyle(.press)
                .disabled(concealed && side == .leading)
                .accessibilityLabel(title).accessibilityIdentifier(identifier).accessibilityHidden((concealed && side == .leading) || !corners.standing)
                .help(title)
                .offset(y: -corners.away).opacity(corners.presence)
                .arrives(scale: 0.6)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .motion(Design.Motion.quick, value: shown)
        .motion(Design.Motion.fade, value: concealed)
        .onChange(of: shown) { _, _ in corners.windows.arrange() }
        .onChange(of: corners.standing) { _, _ in corners.windows.arrange() }
    }
    private var symbol: String { side == .trailing ? "lock.fill" : corners.place == .files ? "folder" : "globe" }
    private var title: String { side == .trailing ? "Lock library" : corners.place == .files ? "Files" : "Browser" }
    private var identifier: String { side == .trailing ? "library.lock" : corners.place == .files ? "browser.files" : "explorer.browser" }
}

/// Put once behind the app's root view: finds the window and follows its size.
struct CornerAnchor: UIViewRepresentable {
    let model: AppModel
    func makeUIView(context: Context) -> AnchorView { let view = AnchorView(); view.model = model; view.isUserInteractionEnabled = false; return view }
    func updateUIView(_ view: AnchorView, context: Context) { view.model = model }

    final class AnchorView: UIView {
        var model: AppModel?
        /// After the update that brings this view: making windows and telling the views who stands where during it makes SwiftUI
        /// ask itself for what it is still working out.
        override func didMoveToWindow() {
            super.didMoveToWindow()
            Task { [weak self] in if let self, let window, let model { model.corners.windows.follow(model, in: window) } }
        }
        override func layoutSubviews() {
            super.layoutSubviews(); arrange()
            // Turning: once more when the system has done all of it.
            window?.rootViewController?.transitionCoordinator?.animate(alongsideTransition: nil) { [weak self] _ in self?.arrange() }
        }
        override func safeAreaInsetsDidChange() { super.safeAreaInsetsDidChange(); arrange() }
        private func arrange() { model?.corners.windows.arrange() }
    }
}

// MARK: Leaving the place free

extension Corners {
    /// The room `bar` leaves free, measured in its window; nil while it is on none.
    fileprivate func room(of bar: UIView) -> CornerRoom? {
        // Not laid out yet: that says nothing about the corners. Believing it would put the system's Back under the
        // browser button, and nobody could leave the page.
        guard let window = bar.window, bar.bounds.width > 1, bar.bounds.height > 1 else { return nil }
        var frame = bar.convert(bar.bounds, to: window)
        // Mirrored layouts put the leading corner on the right.
        if bar.effectiveUserInterfaceLayoutDirection == .rightToLeft { frame.origin.x = window.bounds.width - frame.maxX }
        return room(in: frame, window: window.bounds.size)
    }
}

/// Lies behind a `CornerBar` and tells it what to leave free, and the height that puts its middle in line with the corners.
private struct BarRoomReader: UIViewRepresentable {
    let changed: (CornerRoom, CGFloat) -> Void
    func makeUIView(context: Context) -> ReaderView { let view = ReaderView(); view.changed = changed; view.isUserInteractionEnabled = false; return view }
    func updateUIView(_ view: ReaderView, context: Context) { view.changed = changed; view.read() }

    final class ReaderView: UIView {
        var changed: ((CornerRoom, CGFloat) -> Void)?
        private var last: (CornerRoom, CGFloat)?
        override func didMoveToWindow() {
            super.didMoveToWindow(); read()
            // Again once the screen or sheet it came with has arrived.
            Task { [weak self] in try? await Task.sleep(for: .milliseconds(600)); self?.read() }
        }
        override func layoutSubviews() { super.layoutSubviews(); read() }
        func read() {
            // While the browser's bars are gone they lie elsewhere, which says nothing about their place.
            guard let window, let corners = Corners.of(window), corners.standing, let room = corners.room(of: self) else { return }
            // A bar at the top of the window begins under the clock, also while its screen still moves into place.
            let place = convert(bounds, to: window).minY, clock = corners.places.top
            let height = max(Design.Size.touch, 2 * (corners.middle - (abs(place - clock) < 60 && room != CornerRoom() ? clock : place)))
            if let last, last == (room, height) { return }
            last = (room, height)
            Task { @MainActor [weak self] in self?.changed?(room, height) }
        }
    }
}

/// A bar the app draws itself, across the top of a screen: your controls between the two corners, in line
/// with them. Give it the full width at the top of the safe area. In a pane, a sheet or a docked player that
/// does not reach the corners it simply takes the whole width.
struct CornerBar<Content: View>: View {
    private let spacing: CGFloat
    private let content: Content
    @Environment(\.corners) private var corners
    @State private var measured: CornerRoom?
    @State private var height: CGFloat = 54

    init(spacing: CGFloat = Design.Space.s, @ViewBuilder content: () -> Content) {
        self.spacing = spacing; self.content = content()
    }
    /// Until it is measured, as across the whole window: what stands at its ends must not slide in from under the corners.
    private var room: CornerRoom {
        let beside = Corners.size / 2 + Design.Space.s
        return measured ?? CornerRoom(leading: corners.leading + beside, trailing: corners.lock ? corners.trailing + beside : 0)
    }
    var body: some View {
        // Read here so the bar moves over the moment a corner comes or goes.
        let _ = (corners.place, corners.lock, corners.leading, corners.trailing, corners.middle)
        HStack(spacing: spacing) { content }
            .padding(.leading, max(Design.Space.m, room.leading)).padding(.trailing, max(Design.Space.m, room.trailing))
            .frame(maxWidth: .infinity)
            .frame(height: height < 90 ? height : 54)
            // Only measures: never takes a touch from what lies under the bar.
            .background { BarRoomReader { measured = $0; height = $1 }.allowsHitTesting(false).accessibilityHidden(true) }
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .motion(Design.Motion.quick, value: room)
    }
}

/// Keeps a navigation bar's outer places free where they lie under the corners, puts Back beside the
/// browser corner on pushed pages, and measures where the bar would have put the corner buttons.
struct NavigationChrome<Items: ToolbarContent>: ViewModifier {
    private let items: Items
    /// Nil until measured: a page fills the window unless it lies in a panel.
    @State private var room: CornerRoom?
    @State private var depth = 0
    /// The page lies in a sheet or cover, whose first page is "presented" without having been pushed.
    @State private var covers = false
    @State private var front = false
    @State private var page = UUID()
    @Environment(\.insidePanel) private var insidePanel
    /// True on a pushed page from its first moment, before anything of it can be measured.
    @Environment(\.isPresented) private var isPresented
    @Environment(\.dismiss) private var dismiss
    @Environment(\.corners) private var corners

    init(@ToolbarContentBuilder items: () -> Items) { self.items = items() }

    private var keepsLeading: Bool { corners.place != nil && (room.map { $0.leading > 0 } ?? !insidePanel) }
    private var keepsTrailing: Bool { corners.lock && (room.map { $0.trailing > 0 } ?? !insidePanel) }
    /// The system's Back button would stand under the browser corner.
    private var ownBack: Bool { keepsLeading && pushed }
    /// Known by either sign: without Back nobody leaves the page.
    private var pushed: Bool { depth > 0 || (isPresented && !insidePanel && !covers) }

    func body(content: Content) -> some View {
        content
            .softTop()
            .onAppear { front = true }.onDisappear { front = false; corners.pages.gone(page) }
            .onChange(of: front && pushed, initial: true) { _, shown in
                if shown { corners.pages.shown(page) { dismiss() } } else { corners.pages.gone(page) }
            }
            // Under the clock too, from the first picture: the navigation stack's own ground is black.
            .containerBackground(for: .navigation) { PageBackground() }
            .navigationBarBackButtonHidden(ownBack)
            .background {
                // Follows the corners too: a corner that comes or goes changes what is measured.
                PageProbe(keepsSwipe: ownBack, corners: [corners.place != nil, corners.lock]) { newDepth, newRoom, cover in
                    if depth != newDepth { depth = newDepth }
                    if covers != cover { covers = cover }
                    if let newRoom, room != newRoom { room = newRoom }
                }
                .accessibilityHidden(true)
            }
            .toolbar { bar }
    }
    @ToolbarContentBuilder private var bar: some ToolbarContent {
        if keepsLeading {
            ToolbarItem(placement: .topBarLeading) { CornerGap(side: .leading, measures: !pushed) }.sharedBackgroundVisibility(.hidden)
        }
        if ownBack {
            ToolbarItem(placement: .topBarLeading) {
                Button("Back", systemImage: "chevron.backward") { dismiss() }
                    .labelStyle(.iconOnly).accessibilityIdentifier("page.back")
            }
        }
        items
        if keepsTrailing {
            ToolbarItem(placement: .topBarPinnedTrailing) { CornerGap(side: .trailing, measures: !pushed) }.sharedBackgroundVisibility(.hidden)
        }
    }
}

/// An empty place in a navigation bar, exactly where a button would stand.
private struct CornerGap: View {
    let side: HorizontalEdge
    /// Only the first page of the window tells where the corners are; pushed pages follow.
    let measures: Bool
    var body: some View {
        Color.clear.frame(width: Corners.size, height: Corners.size)
            .background { if measures { CornerProbe(side: side) } }
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// Tells the corners where the gap came to stand, once its bar has settled.
private struct CornerProbe: UIViewRepresentable {
    let side: HorizontalEdge
    func makeUIView(context: Context) -> ProbeView { let view = ProbeView(); view.side = side; view.isUserInteractionEnabled = false; return view }
    func updateUIView(_ view: ProbeView, context: Context) {}

    final class ProbeView: UIView {
        var side = HorizontalEdge.leading
        private var pending: Task<Void, Never>?
        override func didMoveToWindow() { super.didMoveToWindow(); schedule() }
        override func layoutSubviews() { super.layoutSubviews(); schedule() }
        private func schedule() {
            pending?.cancel()
            guard window != nil else { return }
            pending = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(450))
                if !Task.isCancelled { self?.measure() }
            }
        }
        private var presented: Bool {
            var responder: UIResponder? = next
            while let current = responder {
                if let controller = current as? UIViewController { return controller.presentingViewController != nil }
                responder = current.next
            }
            return false
        }
        /// On its way in or already deeper than the first page: `depth` may not have been told yet.
        private var pushed: Bool {
            var responder: UIResponder? = next
            while let current = responder {
                if let bar = current as? UINavigationBar, (bar.items?.count ?? 0) > 1 { return true }
                responder = current.next
            }
            return false
        }
        private func measure() {
            // Only what is in front and in its place tells: not a page under another, nor while the app is away.
            guard let window, window.windowScene?.activationState == .foregroundActive else { return }
            var ancestor = superview
            while let view = ancestor, !(view is UINavigationBar) { ancestor = view.superview }
            guard let bar = ancestor else { return }
            var moving: UIView? = bar
            while let view = moving {
                if view.isHidden || view.alpha < 0.99 || !view.transform.isIdentity || view.layer.animation(forKey: "position") != nil { return }
                moving = view.superview
            }
            let frame = bar.convert(bar.bounds, to: window)
            // Only the window's own bar tells: not a sheet's (as wide as a narrow window, but lower), nor one beside a docked player.
            guard frame.minX <= 1, frame.maxX >= window.bounds.width - 1, !presented, !pushed else { return }
            let middle = convert(CGPoint(x: bounds.midX, y: bounds.midY), to: window)
            let fromLeft = (side == .leading) == (bar.effectiveUserInterfaceLayoutDirection == .leftToRight)
            let inset = fromLeft ? middle.x : window.bounds.width - middle.x
            Corners.of(window)?.measured(leading: side == .leading ? inset : nil, trailing: side == .trailing ? inset : nil, middle: middle.y, width: window.bounds.width)
        }
    }
}

/// How deep in its navigation stack a page lies and what its bar must leave free. Hiding the system's Back
/// button also turns off the swipe from the left edge; this keeps it.
private struct PageProbe: UIViewControllerRepresentable {
    let keepsSwipe: Bool
    let corners: [Bool]
    let changed: (Int, CornerRoom?, Bool) -> Void
    func makeUIViewController(context: Context) -> Controller { let controller = Controller(); controller.changed = changed; controller.keepsSwipe = keepsSwipe; return controller }
    func updateUIViewController(_ controller: Controller, context: Context) { controller.changed = changed; controller.keepsSwipe = keepsSwipe; controller.report() }

    final class Controller: UIViewController, UIGestureRecognizerDelegate {
        var changed: ((Int, CornerRoom?, Bool) -> Void)?
        var keepsSwipe = false { didSet { if keepsSwipe != oldValue { claimSwipe() } } }
        private var visible = false
        private var last: (Int, CornerRoom?)?
        private weak var previous: (any UIGestureRecognizerDelegate)?
        private weak var gesture: UIGestureRecognizer?

        override func viewDidLoad() { super.viewDidLoad(); view.isUserInteractionEnabled = false; view.backgroundColor = .clear }
        override func viewWillAppear(_ animated: Bool) { super.viewWillAppear(animated); report() }
        override func viewDidLayoutSubviews() { super.viewDidLayoutSubviews(); report() }
        override func viewDidAppear(_ animated: Bool) { super.viewDidAppear(animated); visible = true; report(); claimSwipe() }
        override func viewWillDisappear(_ animated: Bool) { super.viewWillDisappear(animated); visible = false; claimSwipe() }

        func report() {
            guard let navigation = navigationController else { return }
            var page: UIViewController = self
            while let parent = page.parent, parent !== navigation { page = parent }
            let now = (navigation.viewControllers.firstIndex(of: page) ?? 0, navigation.navigationBar.window.flatMap { Corners.of($0)?.room(of: navigation.navigationBar) })
            if let last, last == now { return }
            last = now
            let covers = navigation.presentingViewController != nil
            Task { @MainActor [weak self] in self?.changed?(now.0, now.1, covers) }
        }
        private func claimSwipe() {
            if visible, keepsSwipe {
                guard let gesture = navigationController?.interactivePopGestureRecognizer, gesture.delegate !== self else { return }
                previous = gesture.delegate; self.gesture = gesture
                gesture.delegate = self; gesture.isEnabled = true
            } else if let gesture, gesture.delegate === self { gesture.delegate = previous }
        }
        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let navigation = navigationController else { return false }
            return navigation.viewControllers.count > 1 && navigation.transitionCoordinator == nil
        }
    }
}

private struct NoItems: ToolbarContent {
    var shown = false
    var body: some ToolbarContent { if shown { ToolbarItem(placement: .topBarTrailing) { EmptyView() } } }
}
private struct CornersKey: @preconcurrency EnvironmentKey { @MainActor static let defaultValue = Corners() }
private struct InsidePanelKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    /// The corners of the window this view is in; set at the window's root.
    @MainActor var corners: Corners { get { self[CornersKey.self] } set { self[CornersKey.self] = newValue } }
    /// Set by `PanelSheet`: the page starts without room for the corners until measured.
    var insidePanel: Bool { get { self[InsidePanelKey.self] } set { self[InsidePanelKey.self] = newValue } }
}

private struct CornerSuspension: ViewModifier {
    @State private var id = UUID()
    @Environment(\.corners) private var corners
    func body(content: Content) -> some View {
        content.onAppear { corners.suspend(id); corners.windows.arrange() }
            .onDisappear { corners.resume(id); corners.windows.arrange() }
    }
}

extension View {
    /// The title of every page the app owns, in windows, sheets and covers alike; keeps the corners free.
    func appNavigationTitle(_ title: LocalizedStringKey) -> some View {
        navigationTitle(title).modifier(NavigationChrome { NoItems() })
    }
    func appNavigationTitle<S: StringProtocol>(_ title: S) -> some View {
        navigationTitle(title).modifier(NavigationChrome { NoItems() })
    }
    /// With the page's own bar items, in the order given. Leading ones go to `.topBarLeading` (they follow the
    /// browser corner and Back), trailing ones to `.topBarTrailing`; `.principal`, `.bottomBar` and
    /// `.confirmationAction` as usual. Prefer this to a separate `.toolbar`, whose order beside the corners
    /// is up to the system. Never use `.cancellationAction` or `.navigation` on a page that fills the window.
    func appNavigationTitle<S: StringProtocol, Items: ToolbarContent>(_ title: S, @ToolbarContentBuilder items: () -> Items) -> some View {
        navigationTitle(title).modifier(NavigationChrome(items: items))
    }
    /// For a system screen that fills the window and has its own buttons in the corners (document camera).
    func hidesCorners() -> some View { modifier(CornerSuspension()) }
}
