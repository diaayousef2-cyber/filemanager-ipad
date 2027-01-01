import PhotosUI
import SwiftUI
import FileManagerCore

/// The window: the explorer (with Settings pushed over it) or the browser, or both side by side; the stage over them (the
/// full-screen player or document, floating and docked ones, the shelf); and the
/// passcode screen over everything. The browser and lock buttons stand in windows of their own (Corners.swift).
struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.layoutDirection) private var direction
    @State private var room = FeedbackRoom()
    var body: some View {
        let unlocking = model.unlockPrompt
        ZStack {
            // Docks and screens have a left and a right, however the language is written. Inside each screen it counts again.
            StageHost(stage: model.stage, covered: unlocking, direction: direction) { CurrentScreen(direction: direction) }
                .environment(\.layoutDirection, .leftToRight)
                .environment(\.feedbackRoom, room)
                .disabled(unlocking).accessibilityHidden(unlocking)
            // Part of the window rather than a cover of it: it opens and gives way without waiting for a presentation.
            if unlocking { VaultAccessView().screenChange(scale: 1.06).zIndex(1) }
        }
        .modifier(WindowPresentations())
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: { room.floor = $0 }
        .overlay(alignment: .bottom) { Feedback(room: room) }
        .overlay { CornerCarryLayer(carry: model.corners.carry) }
    }
}

/// Explorer or browser. They change in place, the one ahead coming closer. Or both beside each other, each laid out for its own part.
private struct CurrentScreen: View {
    let direction: LayoutDirection
    @EnvironmentObject private var model: AppModel
    @Environment(\.scenePhase) private var phase
    @Environment(\.stageRoom) private var room
    @State private var measured: CGFloat = 0
    /// The divider under a finger.
    @State private var dragged: (share: Double, closes: ScreenSplit.Screen?)?

    var body: some View {
        // `whole` is what both have, with a picture between them; `width` without it.
        let whole = room.width ?? measured, width = whole - room.between
        // While one is carried, as letting go would leave them.
        let now = room.screens ?? model.arrangement
        // Docked pictures leave too little for both: the one used last is alone from the first moment, not after both were squeezed.
        let squeezed = now.split != nil && !room.follows && !ScreenSplit.fits(width) && ScreenSplit.fits(room.whole)
        let split = (squeezed ? nil : now.split).map { split in
            var split = split
            if let dragged { split.setShare(dragged.share, in: width) }
            else if let held = room.held { split.setShare(split.holding(held.screen, at: held.width, in: width), in: width) }
            return split
        }
        let moving = dragged != nil || room.follows, closes = dragged?.closes ?? room.closes
        ZStack {
            // Only until the finger lifts: out of sight, but there.
            let hidden = squeezed ? now.split?.used.other : now.split == nil && room.carries ? now.alone.other : nil
            if now.shows(.files) || room.carries, hidden != .files || room.previews || room.carries {
                @Bindable var model = model
                NavigationStack {
                    ExplorerView().navigationDestination(isPresented: $model.settingsShown) { SettingsView() }
                }
                .environment(\.layoutDirection, direction)
                .modifier(Pane(screen: .files, split: split, width: width, between: room.between, dragging: moving, closes: closes == .files, hidden: hidden == .files, kept: room.kept))
                // Only fades: everything in the folder stands where it stood before the browser came.
                .transition(.opacity.combined(with: .letsGo).animation(Design.Motion.zoom))
            }
            if now.shows(.browser) || room.carries, hidden != .browser || room.previews || room.carries {
                NavigationStack {
                    BrowserView(model: model.activeBrowser, showFiles: { model.leaveBrowser() }, takesKeys: model.browserTakesKeys).id(model.inVault)
                }
                .environment(\.pageLight, nil)
                // The browser measures the keyboard and makes room for it itself (KeyboardProbe). The window's own room for it could stay after a change of apps with
                // the keyboard up, and left the lower half black.
                .ignoresSafeArea(.keyboard)
                .environment(\.layoutDirection, direction)
                .modifier(Pane(screen: .browser, split: split, width: width, between: room.between, dragging: moving, closes: closes == .browser, hidden: hidden == .browser, kept: room.kept))
                .screenChange(scale: 1.04)
            }
            // A picture between them has an edge at each side instead.
            if let split, room.between == 0 { SplitDivider(split: split, width: width, dragged: $dragged).transition(.opacity.animation(Design.Motion.fade)) }
            if model.bothShown {
                ForEach([ScreenSplit.Screen.files, .browser], id: \.self) { screen in
                    let place = (split ?? room.kept ?? model.beside).map { $0.middle(of: screen, in: width, between: room.between) } ?? 0
                    ScreenGrip(screen: screen)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .offset(x: place - ScreenGrip.width / 2)
                        .opacity(split == nil ? 0 : 1)
                        .animation(moving ? nil : Design.Motion.resolved(Design.Motion.move), value: place)
                }
                .transition(.opacity.animation(Design.Motion.fade))
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { if measured != $0 { measured = $0 } }
        .onChange(of: ScreenSplit.fits(width) && !room.previews, initial: true) { _, fits in if fits, !model.roomForTwo { model.roomForTwo = true } }
        .onChange(of: split?.leading) { _, _ in model.corners.windows.settle() }
        // Too narrow for both, and not only for a moment or because the app is out of sight.
        .task(id: width > 0 && !ScreenSplit.fits(width) && phase == .active && !room.previews) {
            guard width > 0, !ScreenSplit.fits(width), phase == .active, !room.previews else { return }
            if !squeezed { do { try await Task.sleep(for: .milliseconds(400)) } catch { return } }
            if !ScreenSplit.fits(width) { model.roomForTwo = false }
        }
        // The ground of the pages themselves: whatever shows between the two has the color of the one that comes.
        .background { PageBackground() }
        .environment(\.pageLight, now.shows(.files) ? model.display.tint : nil)
    }
}

/// One screen's part of the window; all of it while it is alone.
private struct Pane: ViewModifier {
    @EnvironmentObject private var model: AppModel
    let screen: ScreenSplit.Screen
    let split: ScreenSplit?
    let width: CGFloat
    let between: CGFloat
    let dragging: Bool
    /// Let go now, the divider closes it.
    let closes: Bool
    let hidden: Bool
    /// How it stood when it was shown last, as it is only out of sight for a moment.
    let kept: ScreenSplit?
    func body(content: Content) -> some View {
        let split = hidden ? kept ?? split : split
        let own = split.map { CGFloat($0.width(of: screen, in: width)) } ?? width, leads = split?.leading != screen.other, rest = max(0, width + between - own)
        content
            // Keep the grab handle below iPadOS's window drag strip and above both toolbars.
            .padding(.top, split == nil ? 0 : ScreenGrip.height)
            .background { if split != nil { PaneTouch { model.useBeside(screen) }.accessibilityHidden(true) } }
            .opacity(hidden ? 0 : closes ? 0.35 : 1).motion(Design.Motion.quick, value: [closes, hidden])
            .allowsHitTesting(!hidden).accessibilityHidden(hidden)
            .padding(leads ? .trailing : .leading, rest)
            .transaction(value: own) { $0.animation = nil }
            .modifier(RoomChange(room: CGRect(x: leads ? 0 : rest, y: 0, width: own, height: 1), followed: dragging, hidden: hidden))
    }
}

/// Between the two: gives one more room and the other less, and closes the one it is pushed over.
private struct SplitDivider: View {
    @EnvironmentObject private var model: AppModel
    let split: ScreenSplit
    let width: CGFloat
    @Binding var dragged: (share: Double, closes: ScreenSplit.Screen?)?
    @GestureState private var dividing = false

    var body: some View {
        let first = CGFloat(ScreenSplit.leadingWidth(split.share, in: width)), active = dragged != nil
        Rectangle().fill(Design.hairline).frame(width: 1).frame(maxHeight: .infinity)
            .frame(width: 22)
            .overlay {
                Capsule().fill(active ? Design.accent : Color.secondary).frame(width: active ? 7 : 5, height: active ? 64 : 44)
                    .motion(Design.Motion.quick, value: active)
            }
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { model.beside?.setShare(0.5, in: width) }
            .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global).updating($dividing) { _, now, _ in now = true }.onChanged { value in
                // The panes under the finger do not change `beside` until it lets go.
                guard let start = model.beside else { return }
                let next = start.divided(at: start.width(of: start.leading, in: width) + value.translation.width, in: width)
                if next.closes != dragged?.closes { Haptics.tap() } else if next.share == 0.5, let dragged, dragged.share != 0.5 { Haptics.select() }
                dragged = next
            }.onEnded { _ in
                if let end = dragged {
                    if let closes = end.closes { model.endBeside(keeping: closes.other) } else { model.beside?.setShare(end.share, in: width) }
                }
                dragged = nil
            })
            // The finger was taken away without an end: the panes keep what they had.
            .onChange(of: dividing) { _, now in if !now, dragged != nil { dragged = nil } }
            .onDisappear { dragged = nil }
            .hoverEffect(.highlight)
            .accessibilityElement()
            .accessibilityLabel("Divider between Files and the browser")
            .accessibilityValue(Format.percent(split.share))
            .accessibilityAdjustableAction { direction in model.beside?.setShare(split.share + (direction == .increment ? 0.05 : -0.05), in: width) }
            .accessibilityIdentifier("beside.divider")
            .frame(maxWidth: .infinity, alignment: .leading)
            .offset(x: first - 11)
            .ignoresSafeArea()
    }
}

/// Notes which of the two a finger goes to. It never takes a touch from what lies there.
private struct PaneTouch: UIViewRepresentable {
    let touched: () -> Void
    func makeUIView(context: Context) -> TouchView { TouchView() }
    func updateUIView(_ view: TouchView, context: Context) { view.touched = touched }
    static func dismantleUIView(_ view: TouchView, coordinator: ()) { view.detach() }

    final class TouchView: UIView, UIGestureRecognizerDelegate {
        var touched: () -> Void = {}
        private let watcher = UITapGestureRecognizer()
        override init(frame: CGRect) { super.init(frame: frame); isUserInteractionEnabled = false; watcher.delegate = self; watcher.cancelsTouchesInView = false }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
        override func didMoveToWindow() { super.didMoveToWindow(); detach(); window?.addGestureRecognizer(watcher) }
        func detach() { watcher.view?.removeGestureRecognizer(watcher) }
        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            // Not what lies in a sheet over it.
            if bounds.contains(touch.location(in: self)), let page = window?.rootViewController?.view, touch.view?.isDescendant(of: page) == true { touched() }
            return false
        }
    }
}

/// Where the player's bottom bars begin in this window, so that a toast stays above them. Only `Feedback` watches it.
@MainActor @Observable final class FeedbackRoom {
    var floor: CGFloat = 0
    /// By bar: one that leaves must not clear the one that replaces it.
    var tops: [UUID: CGFloat] = [:]
    var clearance: CGFloat { tops.values.min().map { max(0, floor - $0 + Design.Space.s) } ?? 0 }
}

extension EnvironmentValues {
    @Entry var feedbackRoom: FeedbackRoom? = nil
}

/// Running operations and the latest toast.
private struct Feedback: View {
    @EnvironmentObject private var model: AppModel
    let room: FeedbackRoom
    var body: some View {
        ToastHost(model.toasts, bottom: max(model.selecting ? 76 : 20, room.clearance)) { OperationCapsule(center: model.operations) { model.operationsShown = true } }
    }
}

/// Sheets, covers and questions any part of the app may ask for. Owned here, above every screen, so a rebuilt
/// explorer cannot drop them.
private struct WindowPresentations: ViewModifier {
    @EnvironmentObject private var model: AppModel
    func body(content: Content) -> some View {
        @Bindable var model = model
        content
            .message("File Manager", $model.notice)
            .modifier(ExplorerDialogs())
            .photosPicker(isPresented: $model.importingPhotos, selection: $model.pickedPhotos, matching: .any(of: [.images, .videos]), preferredItemEncoding: .current)
            .givesCornersWay(while: model.importingPhotos)
            .sheet(item: $model.thumbnailCandidate) { entry in
                if entry.folder { FolderThumbnailEditor(folder: entry) } else { ThumbnailEditor(entry: entry) }
            }
            .sheet(item: $model.descriptionCandidate) { entry in FileDescriptionEditor(entry: entry) }
            .sheet(isPresented: $model.paletteShown) { CommandPalette() }
            .sheet(isPresented: $model.pictureGroupsShown) { PictureGroupsPanel() }
            .sheet(item: $model.playlistCandidate) { request in AlbumPicker(adding: request.entries, model: model) }
            .sheet(item: $model.albumSheet) { sheet in AlbumPanel(sheet: sheet) }
    }
}
