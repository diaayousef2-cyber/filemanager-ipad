import SwiftUI
import FileManagerCore

/// A picture's own controls, as many as its size holds (`PaneControls`), always in the same order. The ones
/// it has no room for are in its menu, with everything the full-screen player's menu offers for playing.
struct PictureControls: View {
    @Environment(\.corners) private var windowCorners
    @ObservedObject var stage: MediaStage
    @ObservedObject var item: MediaItem
    let window: StageWindow
    let size: CGSize
    let full: StageRect
    let safe: StageRect
    let frame: CGRect
    @State private var adjustingSpeed = false
    private var live: StageLive { stage.live }
    private var owner: String { "picture." + window.id.uuidString + "." }

    var body: some View {
        let corner = beside(PaneControls(width: size.width, height: size.height, resizable: window.mode.dock == nil)), fit = corner.fit
        VStack(spacing: 0) {
            top(fit).padding(.top, corner.down).padding(.leading, corner.room.leading).padding(.trailing, corner.room.trailing)
            Spacer(minLength: 0)
            if fit.playInMiddle, let playback = item.playback {
                PicturePlay(playback: playback, live: live, item: item, window: window.id).floatingGlass(.clear, in: Circle(), interactive: true)
                Spacer(minLength: 0)
            }
            if fit.timelineRow, let playback = item.playback { timeline(playback).frame(height: 30).padding(.horizontal, Design.Space.xs) }
            if !fit.bottom.isEmpty {
                HStack(spacing: 0) {
                    let row = item.playback == nil ? photo(slots: fit.photoSlots) : fit.bottom.filter { $0 != .grip }.map { AnyControl.control($0) }
                    if !row.isEmpty { glass { ForEach(row, id: \.self) { control($0) } } }
                    Spacer(minLength: 0)
                    // Room for the resize grip.
                    if fit.bottom.contains(.grip) { Color.clear.frame(width: CGFloat(PaneControls.Control.grip.width), height: 1) }
                }
            }
        }
        .padding(CGFloat(fit.margin))
        .background {
            LinearGradient(colors: [.black.opacity(0.45), .black.opacity(0.1), .black.opacity(0.45)], startPoint: .top, endPoint: .bottom).allowsHitTesting(false)
        }
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .onDisappear { live.closePanels(of: owner) }
    }

    /// The window's two corners belong to the browser button and the lock. A picture that reaches one puts its
    /// top row in line with it, beside it, or below it where it is too narrow. One too small for either shows what fits
    /// beside the corner; the rest is in its menu.
    private func beside(_ fit: PaneControls) -> (fit: PaneControls, down: CGFloat, room: CornerRoom) {
        let corners = windowCorners, half = Corners.size / 2, margin = CGFloat(fit.margin)
        guard frame.minY < corners.middle + half else { return (fit, 0, CornerRoom()) }
        func tall(_ down: CGFloat) -> Bool { size.height > down + 2 * Corners.size + 2 * margin }
        let line = max(0, corners.middle - half - frame.minY - margin), down = tall(line) ? line : 0
        let room = corners.room(in: CGRect(x: frame.minX, y: frame.minY + margin + down, width: frame.width, height: Corners.size), window: CGSize(width: full.width, height: full.height))
        let controls = CGFloat(fit.top.reduce(0) { $0 + $1.width })
        if controls + room.leading + room.trailing + 2 * margin <= size.width || room == CornerRoom() { return (fit, down, room) }
        let below = corners.middle + half + Design.Space.s - frame.minY - margin
        if tall(below) { return (fit, below, CornerRoom()) }
        let narrow = PaneControls(width: Double(size.width - room.leading - room.trailing), height: Double(size.height), resizable: window.mode.dock == nil)
        return narrow.top.isEmpty ? (fit, down, CornerRoom()) : (narrow, down, room)
    }

    /// Close (and sound) on the left, everything about the window on the right.
    private func top(_ fit: PaneControls) -> some View {
        let controls = fit.top.filter { item.playback != nil || ![.sound, .play, .timeline, .speed].contains($0) }
        let single = fit.bottom.isEmpty
        let leading = single ? controls : controls.filter { $0 == .close || $0 == .sound }, trailing = single ? [] : controls.filter { $0 != .close && $0 != .sound }
        return HStack(spacing: 0) {
            glass { ForEach(leading, id: \.self) { topControl($0, fit: fit) } }
            Spacer(minLength: 0)
            if !trailing.isEmpty { glass { ForEach(trailing, id: \.self) { topControl($0, fit: fit) } } }
        }
    }

    @ViewBuilder private func topControl(_ key: PaneControls.Control, fit: PaneControls) -> some View {
        if key == .menu {
            PlayerMenu(title: "Picture Options", symbol: "ellipsis", id: "picture.more." + item.name,
                       compactRate: fit.compactSpeed ? item.playback : nil, live: live, owner: owner) {
                PictureMenu(stage: stage, item: item, window: window, safe: safe, frame: frame, fit: fit, adjustSpeed: { adjustingSpeed = true })
            }
            .popover(isPresented: $adjustingSpeed) {
                if let playback = item.playback { SpeedPanel(playback: playback).keepsControls(live, owner + "speed") }
            }
        } else { control(.control(key)) }
    }

    private func glass(@ViewBuilder _ content: () -> some View) -> some View {
        HStack(spacing: 0) { content() }.floatingGlass(.clear)
    }

    private enum AnyControl: Hashable { case control(PaneControls.Control), previous, slideshow, next }
    /// A photo's bottom row: the ones beside it, and its slideshow or animation.
    private func photo(slots: Int) -> [AnyControl] {
        guard slots > 0 else { return [] }
        let browse = stage.queueContext(for: item).0.count > 1
        if !browse { return item.pausable ? [.slideshow] : [] }
        if slots == 1 { return item.pausable ? [.slideshow] : [.next] }
        return item.pausable && slots >= 3 ? [.previous, .slideshow, .next] : [.previous, .next]
    }

    @ViewBuilder private func control(_ control: AnyControl) -> some View {
        switch control {
        case let .control(control):
            if let playback = item.playback { player(control, playback) } else { plain(control) }
        case .previous: button("Previous", "chevron.backward", "picture.previous") { stage.advance(item, direction: -1, automatic: false) }
        case .slideshow: button(item.imagePaused ? "Play" : "Pause", item.imagePaused ? "play.fill" : "pause.fill", "picture.play") { item.imagePaused.toggle() }
        case .next: button("Next", "chevron.forward", "picture.next") { stage.advance(item, direction: 1, automatic: false) }
        }
    }

    @ViewBuilder private func player(_ control: PaneControls.Control, _ playback: PlaybackController) -> some View {
        switch control {
        case .play: PicturePlay(playback: playback, live: live, item: item, window: window.id)
        case .sound: SoundButton(playback: playback, live: live, owner: owner, id: "picture.sound." + item.name, name: item.name)
        case .speed: SpeedButton(playback: playback, live: live, owner: owner, id: "picture.speed." + item.name)
        case .back: button("Back Ten Seconds", "gobackward.10", "picture.back") { playback.jump(-10) }
        case .forward: button("Forward Ten Seconds", "goforward.10", "picture.forward") { playback.jump(10) }
        case .timeline: timeline(playback).frame(maxWidth: .infinity).frame(height: 30)
        case .time: PictureClock(clock: playback.clock)
        default: plain(control)
        }
    }

    @ViewBuilder private func plain(_ control: PaneControls.Control) -> some View {
        switch control {
        case .close: button("Close", "xmark", "picture.close") { stage.close(window.id) }
        case .minimize: button("Minimize", "minus", "picture.minimize") { stage.minimize(window.id) }
        case .expand: button("Full Screen", "arrow.up.left.and.arrow.down.right", "picture.expand") { stage.expand(window.id) }
        default: EmptyView()
        }
    }

    private func button(_ title: String, _ symbol: String, _ id: String, _ action: @escaping () -> Void) -> some View {
        IconButton(title + " " + item.name, symbol: symbol, tint: .white) { action(); if stage.item(window.id) != nil { live.showPictureControls(window.id) } }
            .accessibilityIdentifier(id + "." + item.name)
    }
    /// The controls stay while a finger is on the timeline, and hide again a while after it lifts.
    private func timeline(_ playback: PlaybackController) -> some View {
        PlayerTimeline(playback: playback, clock: playback.clock, compact: true, began: { live.holdPictureControls(window.id) }, ended: { live.showPictureControls(window.id) })
    }
}

private struct PicturePlay: View {
    @ObservedObject var playback: PlaybackController
    let live: StageLive
    let item: MediaItem
    let window: UUID
    var body: some View {
        PlayButton(playing: playback.playing, id: "picture.play." + item.name, name: item.name, size: Design.Size.touch) { playback.toggle(); live.showPictureControls(window) }
    }
}

private struct PictureClock: View {
    @ObservedObject var clock: PlaybackClock
    var body: some View {
        Text(PlayerTime.text(clock.seconds)).font(.caption.monospacedDigit().weight(.semibold)).foregroundStyle(.white.opacity(0.9))
            .lineLimit(1).minimumScaleFactor(0.7).frame(width: CGFloat(PaneControls.Control.time.width)).accessibilityHidden(true)
    }
}

/// What a picture's menu holds: playing, where the window stands, all the pictures, the file.
struct PictureMenu: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var stage: MediaStage
    @ObservedObject var item: MediaItem
    let window: StageWindow
    let safe: StageRect
    let frame: CGRect
    let fit: PaneControls
    let adjustSpeed: () -> Void

    private struct PresetSize: Hashable { let title: String; let width: Double }
    private static let sizes = [PresetSize(title: "Small", width: 0.22), PresetSize(title: "Medium", width: 0.36), PresetSize(title: "Half the Screen", width: 0.5), PresetSize(title: "Large", width: 0.62)]

    var body: some View {
        let docked = window.mode.dock
        Section {
            Button("Full Screen", systemImage: "arrow.up.left.and.arrow.down.right") { stage.expand(window.id) }
            if let playback = item.playback {
                if !fit.top.contains(.play) && !fit.bottom.contains(.play) && !fit.playInMiddle {
                    Button(playback.playing ? "Pause" : "Play", systemImage: playback.playing ? "pause.fill" : "play.fill") { playback.toggle() }
                }
                if fit.compactSpeed {
                    Button("Playback Speed…", systemImage: "speedometer", action: adjustSpeed)
                }
                PictureSoundToggle(playback: playback)
            } else if fit.photoSlots < 3 {
                if stage.queueContext(for: item).0.count > 1 {
                    Button("Previous", systemImage: "chevron.backward") { stage.advance(item, direction: -1, automatic: false) }
                    Button("Next", systemImage: "chevron.forward") { stage.advance(item, direction: 1, automatic: false) }
                }
                if item.pausable { Button(item.imagePaused ? "Play" : "Pause", systemImage: item.imagePaused ? "play.fill" : "pause.fill") { item.imagePaused.toggle() } }
            }
            ShareOpenedFileButton(entry: item.file.entry)
            OpenWithMenu(file: item.file, player: item.id)
        }
        Section("Place") {
            if docked != nil { Button("Float", systemImage: "pip") { stage.float(window.id, frame: StageRect(x: 0.3, y: 0.3, width: 0.36, height: 0.36)) } }
            else {
                Menu("Size", systemImage: "aspectratio") { ForEach(Self.sizes, id: \.self) { size in Button(size.title) { resize(to: size.width) } } }
            }
            ForEach(StageDockSide.allCases, id: \.self) { side in
                if docked != side, stage.offers(side, for: window.id) { Button(side.title, systemImage: side.symbol) { stage.dock(window.id, side: side) } }
            }
            Menu("Look", systemImage: "circle.lefthalf.filled") {
                if item.kind != .audio { Toggle("Fill the Window", systemImage: "rectangle.arrowtriangle.2.outward", isOn: $item.fill) }
                Toggle("Touches Pass Through", systemImage: "hand.point.up.left", isOn: Binding(get: { window.passThrough }, set: { stage.setPassThrough(window.id, $0) }))
                Picker("Opacity", selection: Binding(get: { (window.opacity * 100).rounded() / 100 }, set: { stage.setOpacity(window.id, $0) })) {
                    ForEach([1.0, 0.85, 0.7, 0.5, 0.35, 0.2], id: \.self) { Text(Format.percent($0)).tag($0) }
                }
                .pickerStyle(.inline)
            }
        }
        if let playback = item.playback {
            // The same as in the full-screen player, one level down.
            Menu("Playback", systemImage: "play.circle") { PlaybackMenuItems(stage: stage, item: item, playback: playback) }
            if playback.error != nil, !playback.usingVLC, !playback.editedRecording { Button("Try VLC", systemImage: "arrow.triangle.2.circlepath") { playback.error = nil; playback.switchDecoder() } }
        }
        all
        Section {
            Button("Minimize", systemImage: "minus") { stage.minimize(window.id) }
            Button("Close", systemImage: "xmark", role: .destructive) { stage.close(window.id) }
        }
    }

    private var all: some View {
        let floating = stage.state.windows.filter(\.mode.floating).count
        let onScreen = stage.state.windows.filter { $0.mode.placement != nil && !$0.mode.minimized && !$0.mode.expanded }.count
        return Menu("All Pictures", systemImage: "rectangle.on.rectangle") {
            if floating > 1 { Button("Arrange", systemImage: "square.grid.2x2") { stage.arrange(in: safe) } }
            if stage.playerCount > 1 { Button("Pause All", systemImage: "pause") { stage.pauseAll() } }
            if onScreen > 1 { Button("Minimize All", systemImage: "rectangle.stack") { stage.minimizeAll() } }
            // Saved under the next free name; renamed in Picture Groups.
            Button(stage.pictureCount > 1 ? "Save All as a Group" : "Save as a Group", systemImage: "rectangle.on.rectangle.angled") { model.saveCurrentPictures(name: "") }
        }
    }

    /// A preset size around the picture's center, its media's shape kept.
    private func resize(to fraction: Double) {
        let width = fraction * safe.width
        let height = item.aspect.map { width / $0 } ?? fraction * safe.height
        let sized = StageSnap.keepVisible(StageRect(x: frame.midX - width / 2, y: frame.midY - height / 2, width: width, height: height), safe, keep: StageLayout.visible)
        stage.float(window.id, frame: sized.normalized(in: safe))
    }
}

private struct PictureSoundToggle: View {
    @ObservedObject var playback: PlaybackController
    var body: some View { Toggle("Sound", systemImage: "speaker.wave.2", isOn: Binding(get: { !playback.muted }, set: { _ in playback.toggleSound() })) }
}

extension StageDockSide {
    var title: String { switch self { case .leading: return "Dock Left"; case .trailing: return "Dock Right"; case .top: return "Dock Top"; case .bottom: return "Dock Bottom"; case .middle: return "Dock Between" } }
    var symbol: String {
        switch self {
        case .leading: return "rectangle.lefthalf.inset.filled"
        case .trailing: return "rectangle.righthalf.inset.filled"
        case .top: return "rectangle.tophalf.inset.filled"
        case .bottom: return "rectangle.bottomhalf.inset.filled"
        case .middle: return "rectangle.center.inset.filled"
        }
    }
}
