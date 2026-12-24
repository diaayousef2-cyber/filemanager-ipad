import SwiftUI
import FileManagerCore

/// The app beside a dock that opens or closes: already laid out for its new room, it slides from the old one.
private struct RoomChange: ViewModifier {
    let room: CGRect
    @State private var way = CGSize.zero
    func body(content: Content) -> some View {
        content.offset(way).onChange(of: room) { old, new in
            let x = old.minX - new.minX, y = old.minY - new.minY
            // A divider moves it in small steps, which follow the finger. A turned iPad changes the other sides too.
            guard !Design.Motion.reduced, old.width > 1, abs(x) > 24 || abs(y) > 24 else { return }
            way = CGSize(width: x, height: y)
            DispatchQueue.main.async { withAnimation(Design.Motion.resolved(Design.Motion.move)) { way = .zero } }
        }
    }
}

/// The app's window content with the media stage over it. Docked pictures take their side of the
/// screen and the app (explorer, browser, document) lives in what they leave; a full-screen player
/// covers the app, and floating pictures and the shelf float over everything.
struct StageHost<Content: View, Preview: View>: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var stage: MediaStage
    /// The stage as the gesture under way would leave it: the app follows it live.
    @ObservedObject private var pending: StagePreview
    /// A document preview covers the app (but not the stage).
    var previewing = false
    var content: Content
    var preview: Preview

    init(stage: MediaStage, previewing: Bool = false, @ViewBuilder content: () -> Content, @ViewBuilder preview: () -> Preview) {
        self.stage = stage; pending = stage.preview; self.previewing = previewing
        self.content = content(); self.preview = preview()
    }
    /// The app is drawn no more once a full-screen player has covered it.
    @State private var hidden = false
    @State private var hideTask: Task<Void, Never>?

    /// The stage's size and the system bars' insets, measured without the keyboard: pictures and
    /// docks stay put when it shows, while the app itself still makes room for it.
    @State private var full = StageRect(x: 0, y: 0, width: 1, height: 1)
    @State private var safe = StageRect(x: 0, y: 0, width: 1, height: 1)

    var body: some View {
        let base = stage.layout(stage.state, full: full, safe: safe)
        let layout = pending.state.map { stage.layout($0, full: full, safe: safe, preview: true) } ?? base
        let covering = stage.state.covering
        // The reader pins the stack to the top-leading corner (the stage is larger than the safe area).
        GeometryReader { _ in ZStack(alignment: .topLeading) {
            ZStack {
                // Covered, the app takes no touches, keys or VoiceOver focus.
                content
                    .environment(\.thumbnailPlaybackVisible, !covering && !previewing)
                    .disabled(covering || previewing)
                    .accessibilityHidden(covering || previewing)
                preview
            }
            .padding(.leading, max(0, layout.content.minX - safe.minX))
            .padding(.top, max(0, layout.content.minY - safe.minY))
            .padding(.trailing, max(0, safe.maxX - layout.content.maxX))
            .padding(.bottom, max(0, safe.maxY - layout.content.maxY))
            .opacity(hidden && !stage.revealing ? 0 : 1)
            .allowsHitTesting(!covering)
            // Laid out once, for its new room, and moved there as a whole: live while a finger moves a divider.
            .transaction(value: layout.content) { $0.animation = nil }
            .modifier(RoomChange(room: layout.content.cgRect))
            .background { PageBackground() }
            // Always there, so that the first window can grow out of what was tapped too. Empty, it is nothing.
            MediaStageView(stage: stage, live: stage.live, layout: layout, base: base, full: full, safe: safe)
            DropZoneHint(side: pending.dropZone, area: layout.content, full: full, taken: !layout.docks.isEmpty)
            DragRefusalView(content: layout.content.cgRect, safe: safe.cgRect, full: full.cgRect)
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
        .onChange(of: covering, initial: true) { _, value in covered(value) }
    }

    private func measure(_ proxy: GeometryProxy) {
        let insets = proxy.safeAreaInsets
        let nextFull = StageRect(x: 0, y: 0, width: proxy.size.width + insets.leading + insets.trailing, height: proxy.size.height + insets.top + insets.bottom)
        let nextSafe = StageRect(x: insets.leading, y: insets.top, width: proxy.size.width, height: proxy.size.height)
        if nextFull != full { full = nextFull }
        if nextSafe != safe { safe = nextSafe }
    }

    /// The app hides a moment after the player has covered it (so it never flashes) and shows at
    /// once when uncovered. Live thumbnails and the browser's media rest meanwhile.
    private func covered(_ value: Bool) {
        hideTask?.cancel()
        model.contentCovered(value)
        if value {
            hideTask = Task { try? await Task.sleep(for: .milliseconds(500)); if !Task.isCancelled { hidden = true } }
        } else { hidden = false }
    }
}
