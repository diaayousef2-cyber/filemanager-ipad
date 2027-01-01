import SwiftUI
import FileManagerCore

/// The app beside a dock that opens or closes: already laid out for its new room, it slides from the old one.
struct RoomChange: ViewModifier {
    let room: CGRect
    /// A finger moves the edge itself: it is followed however fast it goes.
    var followed = false
    /// Out of sight: it comes back at its new place instead of moving there over everything else.
    var hidden = false
    @State private var way = CGSize.zero
    func body(content: Content) -> some View {
        content.offset(way).onChange(of: Place(room: room, hidden: hidden)) { was, now in
            let old = was.room, new = now.room, x = old.minX - new.minX, y = old.minY - new.minY
            // A divider moves it in small steps, which follow the finger. A turned iPad changes the other sides too.
            guard !followed, !was.hidden, !now.hidden, !Design.Motion.reduced, old.width > 1, abs(x) > 24 || abs(y) > 24 else { return }
            var still = Transaction(animation: nil); still.disablesAnimations = true
            withTransaction(still) { way = CGSize(width: x, height: y) }
            DispatchQueue.main.async { withAnimation(Design.Motion.resolved(Design.Motion.move)) { way = .zero } }
        }
    }
    private struct Place: Equatable { let room: CGRect, hidden: Bool }
}

/// What the docks leave for the app. Known in the same step as the docks change: measured by the screens themselves it came one step
/// later, and both were laid out twice, the first time far too narrow.
struct StageRoom: Equatable {
    /// Nil before the stage has been measured.
    var width: CGFloat?
    /// The width without any dock.
    var whole: CGFloat = 0
    /// What a dock between the two screens takes out of the width.
    var between: CGFloat = 0
    /// A drag shows how it would be: nothing is settled.
    var previews = false
    /// The edge of a dock is under a finger.
    var follows = false
    /// The screen that keeps its width meanwhile, and the one that would close.
    var held: MediaStage.Held?
    var closes: ScreenSplit.Screen?
    /// Files and the browser as a carried one would leave them, whether one is carried at all, and how the one out of sight stood last.
    var screens: ScreenArrangement?
    var carries = false
    var kept: ScreenSplit?
}
extension EnvironmentValues {
    @Entry var stageRoom = StageRoom()
    /// The full-screen or document cover's settling delay has elapsed. A native backing view can
    /// disappear entirely now, and must be back as soon as the stage begins its reveal.
    @Entry var stageHidesExplorerBacking = false
}

/// The app's window content with the media stage over it. Docked pictures take their side of the
/// screen and the app (explorer, browser) lives in what they leave; a full-screen player or document
/// covers the app, and floating pictures and the shelf float over everything.
struct StageHost<Content: View>: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var stage: MediaStage
    /// The stage as the gesture under way would leave it: the app follows it live.
    @ObservedObject private var pending: StagePreview
    /// The passcode screen covers the app and the stage.
    var covered = false
    /// The language's own order, for the documents.
    var direction = LayoutDirection.leftToRight
    var content: Content

    init(stage: MediaStage, covered: Bool = false, direction: LayoutDirection = .leftToRight, @ViewBuilder content: () -> Content) {
        self.stage = stage; pending = stage.preview; self.covered = covered; self.direction = direction
        self.content = content()
    }
    /// Native content backing can stop drawing once a cover has settled.
    private enum Cover: Equatable { case none, passcode, window }
    @State private var settledCover = Cover.none
    @State private var hideTask: Task<Void, Never>?

    /// The stage's size and the system bars' insets, measured without the keyboard: pictures and
    /// docks stay put when it shows, while the app itself still makes room for it.
    @State private var full = StageRect(x: 0, y: 0, width: 1, height: 1)
    @State private var safe = StageRect(x: 0, y: 0, width: 1, height: 1)

    var body: some View {
        let base = stage.layout(stage.state, full: full, safe: safe)
        let layout = pending.state.map { stage.layout($0, full: full, safe: safe, preview: true) } ?? base
        // A screen that would give its place away stays as it is, under what comes.
        let room = pending.keepsApp ? base : layout
        let covering = stage.state.covering
        let cover: Cover = covering ? .window : (covered ? .passcode : .none)
        let hidden = cover != .none && settledCover == cover
        // The reader pins the stack to the top-leading corner (the stage is larger than the safe area).
        GeometryReader { _ in ZStack(alignment: .topLeading) {
            // Covered, the app takes no touches, keys or VoiceOver focus.
            content
                .environment(\.stageRoom, stageRoom(room))
                .environment(\.thumbnailPlaybackVisible, !covering && !covered)
                .environment(\.stageHidesExplorerBacking, hidden && (covered || (covering && !stage.revealing)))
                .disabled(covering || covered)
                .accessibilityHidden(covering || covered)
                .padding(.leading, max(0, room.content.minX - safe.minX))
                .padding(.top, max(0, room.content.minY - safe.minY))
                .padding(.trailing, max(0, safe.maxX - room.content.maxX))
                .padding(.bottom, max(0, safe.maxY - room.content.maxY))
                // Exactly the safe area. The stack is as tall as the stage, which reaches under the clock, and gave the app that height:
                // every page ended that much too low, with the bars at its bottom cut off by the edge of the screen.
                .frame(width: full.width > 1 ? CGFloat(safe.width) : nil, height: full.width > 1 ? CGFloat(safe.height) : nil)
                .opacity(covering && hidden && !stage.revealing ? 0 : 1)
                .allowsHitTesting(!covering)
                // Laid out once, for its new room, and moved there as a whole: live while a finger moves a divider.
                .transaction(value: room.content) { $0.animation = nil }
                .modifier(RoomChange(room: room.content.cgRect, followed: pending.follows))
                .background { PageBackground() }
            // Always there, so that the first window can grow out of what was tapped too. Empty, it is nothing.
            DockGrounds(stage: stage, layout: layout, full: full).zIndex(StageDocuments.Level.ground)
            StageDocuments(stage: stage, live: stage.live, layout: layout, base: base, full: full, safe: safe, direction: direction)
            MediaStageView(stage: stage, live: stage.live, layout: layout, base: base, full: full, safe: safe).zIndex(StageDocuments.Level.pictures)
            StageLanding(live: stage.live, landing: stage.landing(in: layout), full: full).zIndex(StageDocuments.Level.landing).allowsHitTesting(false)
            if model.dockableDrag != nil {
                FileDropCatcher(stage: stage).frame(width: full.width, height: full.height).ignoresSafeArea().accessibilityHidden(true).zIndex(StageDocuments.Level.drops)
            }
        } }
        .background {
            GeometryReader { proxy in
                Color.clear
                    .onAppear { measure(proxy) }
                    .onChange(of: proxy.size) { _, _ in measure(proxy) }
                    .onChange(of: proxy.safeAreaInsets) { _, _ in measure(proxy) }
            }
            .ignoresSafeArea(.keyboard)
        }
        .onChange(of: covering, initial: true) { _, value in model.contentCovered(value) }
        .onChange(of: cover, initial: true) { _, value in covered(value) }
        .onDisappear { hideTask?.cancel(); settledCover = .none }
        // The two corners stand beside docked pictures, not on them.
        .onChange(of: room.docks.isEmpty || stage.state.expanded != nil ? nil : room.content.cgRect, initial: true) { _, area in model.corners.windows.stay(in: area) }
    }

    private func stageRoom(_ layout: StageLayout) -> StageRoom {
        guard full.width > 1 else { return StageRoom() }
        return StageRoom(width: CGFloat(max(0, min(safe.maxX, layout.content.maxX) - max(safe.minX, layout.content.minX))), whole: CGFloat(safe.width),
                         between: CGFloat(layout.between?.width ?? 0), previews: pending.state != nil && !pending.follows,
                         follows: pending.follows, held: pending.held, closes: pending.closes,
                         screens: pending.screens, carries: pending.carries, kept: pending.kept)
    }

    private func measure(_ proxy: GeometryProxy) {
        let insets = proxy.safeAreaInsets
        let nextFull = StageRect(x: 0, y: 0, width: proxy.size.width + insets.leading + insets.trailing, height: proxy.size.height + insets.top + insets.bottom)
        let nextSafe = StageRect(x: insets.leading, y: insets.top, width: proxy.size.width, height: proxy.size.height)
        if nextFull != full { full = nextFull }
        if nextSafe != safe { safe = nextSafe }
        stage.space = (nextFull, nextSafe)
    }

    /// The backing hides a moment after a cover arrives (so it never flashes) and shows at
    /// once when uncovering. Reuse one timer even when a document gives way to a player.
    private func covered(_ cover: Cover) {
        hideTask?.cancel()
        settledCover = .none
        if cover != .none {
            hideTask = Task { try? await Task.sleep(for: .milliseconds(500)); if !Task.isCancelled { settledCover = cover } }
        }
    }
}
