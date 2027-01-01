import SwiftUI
import FileManagerCore

/// A geometry-only report for a mounted bottom bar. Its reference identity
/// survives redraws without observing playback or storing geometry in view
/// state. A report that leaves the screen cannot clear its replacement.
@MainActor private final class BottomChromeReport {
    private let token = UUID()
    private var measured = CGRect.null
    private weak var geometry: PlayerFeedbackGeometry?

    func measure(_ rect: CGRect) {
        measured = rect
        geometry?.setBar(rect, token: token)
    }

    func attach(to geometry: PlayerFeedbackGeometry?) {
        if self.geometry !== geometry { self.geometry?.removeBar(token) }
        self.geometry = geometry
        geometry?.setBar(measured, token: token)
    }

    func detach() {
        geometry?.removeBar(token)
        geometry = nil
    }
}

@MainActor private struct ReportBottomChrome: ViewModifier {
    @Environment(\.playerFeedbackGeometry) private var geometry
    @State private var report = BottomChromeReport()

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { report.measure($0) }
            .onAppear { report.attach(to: geometry) }
            .onDisappear { report.detach() }
    }
}

/// The full-screen player's controls over its media: a bar at the top, the transport and timeline on one
/// piece of glass at the bottom. Both leave while something plays and come back with a tap.
///
/// The picture itself is `MediaCanvas`, drawn beneath by the stage; what fingers do is `PlayerTouch`; the
/// bars are in `PlayerBars.swift`, the controls every player shares in `PlayerControls.swift`.
struct PlayerScreen: View {
    @ObservedObject var stage: MediaStage
    /// Not observed: it changes with every movement of a finger. What matters here comes in as values.
    let live: StageLive
    @ObservedObject var item: MediaItem
    let expanded: Bool
    let controlsVisible: Bool
    /// Plain keys are the player's: nothing else is open.
    let keys: Bool
    /// The player's frame on the stage, the stage and its safe area (stage points).
    let frame: CGRect
    let full: StageRect
    let safe: StageRect
    /// The device's safe area over this player.
    let insets: EdgeInsets
    @StateObject private var touch: PlayerTouch
    @State private var sheet: PlayerSheet?
    /// Asked whether to write an edited recording out as a full video.
    @State private var flattening = false
    @EnvironmentObject private var model: AppModel

    init(stage: MediaStage, item: MediaItem, expanded: Bool, controlsVisible: Bool, keys: Bool, frame: CGRect, full: StageRect, safe: StageRect, insets: EdgeInsets) {
        self.stage = stage; live = stage.live; self.item = item; self.expanded = expanded; self.controlsVisible = controlsVisible; self.keys = keys
        self.frame = frame; self.full = full; self.safe = safe; self.insets = insets
        _touch = StateObject(wrappedValue: PlayerTouch(stage: stage, item: item))
    }

    /// Its panels are its own, also while the next item in the window already shows.
    private var owner: String { "player.\(UInt(bitPattern: ObjectIdentifier(item)))." }
    /// Of the glass at the bottom.
    private var barWidth: Double { max(240, min(1080, Double(frame.width - insets.leading - insets.trailing) - 2 * Double(Design.Space.m))) }

    var body: some View {
        ZStack {
            MediaInteractionSurface(viewport: $item.viewport, stretch: $item.stretch, name: item.name, contentSize: { item.playback?.videoSize ?? item.imageSize }, actions: touch.actions)
            if let playback = item.playback {
                PlayerMiddle(playback: playback, window: item.id, touch: touch, insets: insets, controlsVisible: controlsVisible)
            } else if let error = item.error {
                FailureState("Cannot Show This File", message: error, file: item.file, player: item.id)
            }
            if let hud = touch.hud {
                PlayerHUDView(hud: hud, size: frame.size, insets: insets).allowsHitTesting(false).transition(.opacity.combined(with: .scale(scale: 0.92)))
            }
            shade
            bars
        }
        .environment(\.colorScheme, .dark)
        .statusBarHidden(!controlsVisible)
        .persistentSystemOverlays(controlsVisible ? .automatic : .hidden)
        .background(VolumeHost())
        .background {
            if keys, sheet == nil, !flattening, model.playlistCandidate == nil {
                PlayerShortcuts(stage: stage, live: live, item: item, expanded: expanded, close: touch.close)
            }
        }
        .onChange(of: Place(frame: frame, full: full, safe: safe, expanded: expanded), initial: true) { _, place in
            touch.frame = place.frame; touch.full = place.full; touch.safe = place.safe; touch.expanded = place.expanded
        }
        .onReceive(NotificationCenter.default.publisher(for: MediaSession.volumeChanged)) { note in
            if let level = note.userInfo?["level"] as? Float { touch.show(.volume(level), for: 0.9) }
        }
        .onChange(of: sheet == nil && !flattening) { _, closed in live.panel(owner + "sheet", open: !closed) }
        .onDisappear { touch.end(); live.closePanels(of: owner) }
        .sheet(item: $sheet, content: open)
        .confirmationDialog("Make “\(item.title)” a full video?", isPresented: $flattening, titleVisibility: .visible) {
            Button("Replace the Original") { model.makeFullVideo(item, keepOriginal: false) }
            Button("Keep the Original Too") { model.makeFullVideo(item, keepOriginal: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This recording was edited after it was made (trimmed or slowed in Photos): its file still holds what the edit hides, and some players show all of it. The edit is encoded as a video of its own. Replaced, the original goes to Recently Deleted.")
        }
    }

    private struct Place: Equatable { let frame: CGRect, full: StageRect, safe: StageRect, expanded: Bool }

    /// Darkens the picture a little behind the glass, so white stays readable over snow.
    private var shade: some View {
        VStack(spacing: 0) {
            LinearGradient(colors: [.black.opacity(0.55), .clear], startPoint: .top, endPoint: .bottom).frame(height: insets.top + 110)
            Spacer(minLength: 0)
            LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .top, endPoint: .bottom).frame(height: insets.bottom + 190)
        }
        .opacity(controlsVisible ? 1 : 0)
        .allowsHitTesting(false).accessibilityHidden(true)
    }

    private var bars: some View {
        VStack(spacing: Design.Space.s) {
            if controlsVisible {
                PlayerTopBar(stage: stage, live: live, item: item, touch: touch, owner: owner, expanded: expanded, width: Double(frame.width), sheet: $sheet, flattening: $flattening)
                    .padding(.leading, insets.leading).padding(.trailing, insets.trailing)
                    .arrives(y: -24)
            }
            Spacer(minLength: 0)
            if let playback = item.playback {
                PlayerNotices(stage: stage, live: live, item: item, playback: playback, controlsVisible: controlsVisible, flattening: $flattening)
                    .frame(width: barWidth)
            }
            if controlsVisible {
                Group {
                    if let playback = item.playback {
                        PlayerBottomBar(stage: stage, live: live, item: item, playback: playback, touch: touch, owner: owner, width: barWidth, sheet: $sheet)
                    } else { PhotoBottomBar(stage: stage, live: live, item: item, owner: owner) }
                }
                .modifier(ReportBottomChrome())
                .arrives(y: 30)
            }
        }
        .padding(.top, insets.top).padding(.bottom, insets.bottom + Design.Space.s)
    }

    @ViewBuilder private func open(_ sheet: PlayerSheet) -> some View {
        switch sheet {
        case .editor: if let playback = item.playback { EditorView(playback: playback, file: item.file) }
        case .clipStudio: ClipEditorView(model: model, clips: [item.file.entry])
        case .frames: if let playback = item.playback { FrameRangeSheet(playback: playback, entry: item.file.entry) }
        }
    }
}

/// The middle of the player: waiting, errors in place, and the words of a song.
private struct PlayerMiddle: View {
    @ObservedObject var playback: PlaybackController
    let window: UUID
    @ObservedObject var touch: PlayerTouch
    let insets: EdgeInsets
    let controlsVisible: Bool
    var body: some View {
        ZStack {
            if playback.hasLyrics {
                GeometryReader { geometry in
                    if let place = AudioLayout(geometry.size, insets: insets, lyrics: true).lyrics {
                        LyricsView(playback: playback).frame(width: place.width, height: place.height).position(x: place.midX, y: place.midY)
                    }
                }
                .transition(.opacity)
            }
            // The transport shows it itself while it is on screen.
            if playback.waiting && playback.playing && !playback.scrubbing && !controlsVisible {
                ProgressRing(size: 44).padding(Design.Space.l).floatingGlass(.clear, in: Circle()).allowsHitTesting(false).arrives(scale: 0.8)
            }
            if let error = playback.error { problem(error).arrives(y: 20, scale: 0.94) }
        }
        .motion(Design.Motion.quick, value: playback.waiting)
        .motion(Design.Motion.move, value: playback.error)
    }
    private func problem(_ error: String) -> some View {
        // Nothing plays at all, or only something beside it failed (a subtitle file, a saved frame).
        let stuck = playback.duration <= 0
        return VStack(spacing: Design.Space.m) {
            Label(stuck ? "This Cannot Be Played" : "That Did Not Work", systemImage: "exclamationmark.triangle.fill").font(.headline)
            Text(error).font(.subheadline).foregroundStyle(.white.opacity(0.8)).multilineTextAlignment(.center)
            HStack(spacing: Design.Space.s) {
                if stuck { OpenWithMenu(file: playback.file, player: window).labelStyle(.titleOnly).rowAction() }
                if stuck, !playback.usingVLC, !playback.editedRecording, playback.file.refusal == nil { Button("Try VLC", action: playback.switchDecoder).rowAction(prominent: true) }
                Button("OK") { playback.error = nil }.rowAction()
            }
        }
        .foregroundStyle(.white).padding(Design.Space.xl).frame(maxWidth: Design.Size.message)
        .floatingGlass(.regular, in: .rounded(Design.Radius.panel))
        .padding(Design.Space.xl)
        .accessibilityElement(children: .contain)
    }
}

/// Offers that come by themselves above the bar: where playback went on from, what comes next, and that an
/// edited recording can be made whole.
private struct PlayerNotices: View {
    @ObservedObject var stage: MediaStage
    let live: StageLive
    @ObservedObject var item: MediaItem
    @ObservedObject var playback: PlaybackController
    let controlsVisible: Bool
    @Binding var flattening: Bool
    @State private var hidden = false

    var body: some View {
        let next = playback.endsSoon && playback.playing && !hidden ? stage.upcoming(item) : nil
        HStack(alignment: .bottom, spacing: Design.Space.s) {
            if let from = playback.resumedFrom { ResumeBanner(playback: playback, from: from).arrives(y: 16, scale: 0.94, anchor: .bottomLeading) }
            Spacer(minLength: 0)
            if let next {
                UpNextCard(playback: playback, clock: playback.clock, entry: next) { stage.jump(item, to: next) } dismiss: { hidden = true }
                    .arrives(y: 16, scale: 0.9, anchor: .bottomTrailing)
            } else if controlsVisible, playback.editedRecording, playback.asset != nil {
                Button { flattening = true } label: {
                    Label("Full Video", systemImage: "film.stack").font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                        .padding(.horizontal, Design.Space.l).frame(minHeight: Design.Size.touch).floatingGlass(.clear, interactive: true)
                }
                .buttonStyle(.press).accessibilityLabel("Make a full video of this edit").accessibilityIdentifier("player.flatten")
                .arrives(y: 16)
            }
        }
        .motion(Design.Motion.move, value: playback.resumedFrom)
        .motion(Design.Motion.move, value: next?.id)
        .onChange(of: playback.endsSoon) { _, soon in if !soon { hidden = false } }
        // Paused, the bars stay; playing again they leave after a moment. An item that ends and gives way to
        // the next one does not bring them back.
        .onChange(of: playback.playing) { _, playing in
            if playing { if controlsVisible { live.showControls() } } else if !playback.scrubbing, playback.activity != .ended { live.keepControls() }
        }
    }
}
