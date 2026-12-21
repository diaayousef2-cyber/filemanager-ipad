import SwiftUI
import AVFoundation
import FileManagerCore

/// A video's thumbnail: automatic (a still a moment in, middle square), a still frame, or a live
/// loop of a few frames from a segment. A square box shows what the tile will show: pinch to zoom
/// and drag (one or two fingers) to move the picture under it; double-tap to fit it again. Save
/// stores the choice with the file and drops the images rendered for the old one.
struct ThumbnailEditor: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let entry: ExplorerEntry
    var onSave: ((ThumbnailChoice?) -> Void)? = nil
    @StateObject private var playback = EditorPlayback()
    @State private var mode = Mode.automatic
    @State private var still = 0.0
    @State private var start = 0.0
    @State private var end = 4.0
    @State private var countText = "5"
    @State private var placement = CropPlacement()
    @State private var editingRange = false
    @State private var strip: [CGImage] = []
    @State private var stripMaking = false
    @State private var stripRequest = UUID()
    @State private var configured = false
    private var canSave: Bool {
        if mode == .automatic { return true }
        guard playback.ready else { return false }
        return mode != .live || (end - start >= LiveFramePlan.minimumLength - 1e-9 && end <= playback.duration + 1e-9 && !countProblem)
    }
    @FocusState private var countFocused: Bool

    enum Mode: String, CaseIterable, Identifiable {
        case automatic = "Automatic", still = "Still", live = "Live"
        var id: String { rawValue }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Design.Space.l) {
                    Picker("Thumbnail", selection: $mode) { ForEach(Mode.allCases) { Text($0.rawValue).tag($0) } }
                        .pickerStyle(.segmented)
                    stage
                    // The controls never depend on frames being ready, so nothing jumps or disappears
                    // while previews are made.
                    switch mode {
                    case .automatic: automaticNote
                    case .still: stillControls
                    case .live: liveControls
                    }
                }
                .motion(Design.Motion.move, value: mode)
                .padding(Design.Space.xl)
                .frame(maxWidth: 768)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Design.canvas)
            .navigationTitle("Thumbnail")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save", action: save).fontWeight(.semibold).disabled(!canSave) }
                ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("Done") { countFocused = false } }
            }
        }
        .presentationDetents([.large])
        .presentationSizing(.page)
        .interactiveDismissDisabled(playback.ready && mode != .automatic)
        .task { await open() }
        .task(id: StripKey(mode: mode, start: start, end: end, count: count, placement: placement, ready: playback.ready, editing: editingRange, valid: canSave)) { await makeStrip() }
        .onChange(of: mode) { _, _ in applyMode() }
        .onChange(of: countFocused) { _, focused in if !focused { countText = String(count) } }
        .onDisappear { playback.close(model: model) }
    }

    // MARK: Stage

    private var stage: some View {
        ZStack {
            Color.black
            if playback.ready {
                CropStage(player: playback.player, aspect: playback.aspect, placement: $placement, interactive: mode != .automatic)
            } else if let failure = playback.failure {
                ContentUnavailableView("Can’t Open the Video", systemImage: "film", description: Text(failure)).foregroundStyle(.white)
            } else {
                ProgressView().tint(.white)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: Design.Radius.panel, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Thumbnail preview")
        .accessibilityHint(mode == .automatic ? "" : "Use two fingers to zoom or move. One finger scrolls. Two-finger double-tap resets the crop.")
    }

    private var automaticNote: some View {
        Label("A frame a moment into the video, cropped to its middle square.", systemImage: "wand.and.stars")
            .font(.callout).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Design.Space.l)
            .background(Design.panel, in: RoundedRectangle(cornerRadius: Design.Radius.tile, style: .continuous))
    }

    // MARK: Still

    private var stillControls: some View {
        VStack(spacing: Design.Space.m) {
            HStack(spacing: Design.Space.m) {
                Button { step(-1) } label: { Image(systemName: "backward.frame.fill").frame(width: Design.Size.touch, height: Design.Size.touch) }
                    .buttonStyle(.press).accessibilityLabel("Previous frame")
                Slider(value: Binding(get: { still }, set: { still = $0; playback.seek(to: $0) }), in: 0...max(0.01, playback.duration - LiveFramePlan.tail)) { Text("Frame") }
                    .accessibilityValue(PlayerTime.text(still))
                Button { step(1) } label: { Image(systemName: "forward.frame.fill").frame(width: Design.Size.touch, height: Design.Size.touch) }
                    .buttonStyle(.press).accessibilityLabel("Next frame")
            }
            HStack {
                Text(FrameMath.timecode(still, fps: playback.fps)).font(.subheadline.monospacedDigit().weight(.medium))
                Spacer()
                Text(PlayerTime.text(playback.duration)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .padding(Design.Space.l)
        .background(Design.panel, in: RoundedRectangle(cornerRadius: Design.Radius.tile, style: .continuous))
        .disabled(!playback.ready)
    }
    private func step(_ frames: Int) {
        let target = min(max(0, still + Double(frames) / max(1, playback.fps)), max(0, playback.duration - LiveFramePlan.tail))
        still = target; playback.seek(to: target)
    }

    // MARK: Live

    /// The frame count, as typed, kept between 2 and 60.
    private var count: Int { LiveFramePlan.clampedCount(Int(countText.trimmingCharacters(in: .whitespaces)) ?? LiveFramePlan.minimumFrames) }
    private var countProblem: Bool {
        guard let typed = Int(countText.trimmingCharacters(in: .whitespaces)) else { return true }
        return typed < LiveFramePlan.minimumFrames || typed > LiveFramePlan.maximumFrames
    }
    private var times: [Double] { LiveFramePlan.times(start: start, end: end, count: count, duration: playback.duration) }

    private var liveControls: some View {
        VStack(alignment: .leading, spacing: Design.Space.m) {
            HStack {
                Text(FrameMath.timecode(start, fps: playback.fps) + " – " + FrameMath.timecode(end, fps: playback.fps))
                    .font(.subheadline.monospacedDigit().weight(.medium))
                Spacer()
                Text(PlayerTime.text(end - start) + " segment").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            if playback.ready && playback.duration < LiveFramePlan.minimumLength {
                Text("This clip is too short for a live thumbnail. Choose Still instead.").font(.caption).foregroundStyle(.secondary)
            }
            RangeSlider(lower: $start, upper: $end, bounds: 0...max(0.001, playback.duration), minimumGap: min(LiveFramePlan.minimumLength, playback.duration),
                        marks: times) { edge in
                editingRange = edge != nil
                switch edge {
                case .leading?: playback.scrub(to: start)
                case .trailing?: playback.scrub(to: end)
                case nil: playback.loop(start: start, end: end)
                }
            }
            HStack(spacing: Design.Space.m) {
                Text("Frames")
                TextField("Frames", text: $countText)
                    .keyboardType(.numberPad).focused($countFocused)
                    .multilineTextAlignment(.center).font(.body.monospacedDigit())
                    .frame(width: 64).padding(.vertical, 6)
                    .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: Design.Radius.small, style: .continuous))
                    .onSubmit { countText = String(count) }
                    .accessibilityLabel("Number of frames")
                Stepper("Frames", value: Binding(get: { count }, set: { countText = String(LiveFramePlan.clampedCount($0)) }),
                        in: LiveFramePlan.minimumFrames...LiveFramePlan.maximumFrames).labelsHidden()
                Spacer()
                Text(countProblem ? "2 to 60 frames" : "one every " + spacingText).font(.caption).foregroundStyle(countProblem ? .orange : .secondary)
            }
            stripView
        }
        .padding(Design.Space.l)
        .background(Design.panel, in: RoundedRectangle(cornerRadius: Design.Radius.tile, style: .continuous))
        .disabled(!playback.ready)
    }
    private var spacingText: String {
        let spacing = (end - start) / Double(count - 1)
        return spacing.formatted(.number.precision(.fractionLength(spacing < 1 ? 2 : 1))) + " s"
    }
    /// The frames the tile will flip, and the tile itself, animated.
    private var stripView: some View {
        HStack(spacing: Design.Space.m) {
            ZStack {
                Rectangle().fill(Color(uiColor: .tertiarySystemFill))
                if strip.count >= 2 {
                    FlipbookView(frames: FrameSet(frames: strip, interval: LiveFramePlan.interval(start: start, end: end, count: strip.count)))
                } else if let first = strip.first { Image(decorative: first, scale: 1).resizable().scaledToFill() }
                if stripMaking { ProgressView().controlSize(.small) }
            }
            .frame(width: 88, height: 88)
            .clipShape(RoundedRectangle(cornerRadius: Design.Radius.small, style: .continuous))
            .accessibilityLabel("Live thumbnail preview")
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 3) {
                    ForEach(Array(times.enumerated()), id: \.offset) { index, _ in
                        ZStack {
                            Rectangle().fill(Color(uiColor: .tertiarySystemFill))
                            if index < strip.count { Image(decorative: strip[index], scale: 1).resizable().scaledToFill() }
                        }
                        .frame(width: 42, height: 42).clipped()
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }
                }
            }
            .frame(height: 42)
            .accessibilityHidden(true)
        }
        .frame(height: 88)
    }
    private struct StripKey: Equatable { let mode: Mode; let start: Double; let end: Double; let count: Int; let placement: CropPlacement; let ready: Bool; let editing: Bool; let valid: Bool }
    /// The frames for the current choice, a moment after the fingers rest.
    private func makeStrip() async {
        let request = UUID(); stripRequest = request
        guard mode == .live, playback.ready, !editingRange, canSave else { stripMaking = false; return }
        try? await Task.sleep(for: .milliseconds(350))
        guard !Task.isCancelled, stripRequest == request else { return }
        stripMaking = true
        defer { if stripRequest == request { stripMaking = false } }
        let made = await playback.frames(at: times, crop: placement.crop(aspect: playback.aspect), side: 168)
        guard !Task.isCancelled, stripRequest == request else { return }
        strip = made
    }

    // MARK: Opening and saving

    private func open() async {
        await playback.open(entry, model: model)
        guard playback.ready else { return }
        let duration = playback.duration
        let choice = entry.thumbnail
        switch choice?.mode {
        case .still?: mode = .still
        case .live?: mode = .live
        case nil: mode = .automatic
        }
        still = choice.map { ThumbnailPlan.stillTime($0.start, duration: duration) } ?? ThumbnailPlan.defaultStillTime(duration: duration)
        if let choice, choice.mode == .live {
            (start, end) = LiveFramePlan.segment(start: choice.start, end: choice.end, duration: duration)
            countText = String(choice.frames)
        } else {
            (start, end) = LiveFramePlan.segment(start: still, end: still + 4, duration: duration)
        }
        placement = CropPlacement(crop: choice?.crop, aspect: playback.aspect)
        configured = true
        applyMode()
    }
    private func applyMode() {
        guard configured else { return }
        switch mode {
        case .automatic:
            placement = CropPlacement()
            playback.show(at: ThumbnailPlan.defaultStillTime(duration: playback.duration))
        case .still: playback.show(at: still)
        case .live: playback.loop(start: start, end: end)
        }
    }
    private func save() {
        guard canSave else { return }
        countFocused = false
        let crop: ThumbnailCrop? = placement.clamped(aspect: playback.aspect) == CropPlacement() ? nil : placement.crop(aspect: playback.aspect)
        let choice: ThumbnailChoice?
        switch mode {
        case .automatic: choice = nil
        case .still: choice = .still(at: max(0, still), crop: crop)
        case .live: choice = ThumbnailChoice(mode: .live, start: start, end: end, frames: count, crop: crop)
        }
        // No new revision or disk write if the displayed choice is unchanged.
        if choice == nil && entry.thumbnail == nil || choice.flatMap({ selected in entry.thumbnail.map { selected.samePresentation(as: $0) } }) == true { dismiss(); return }
        if let onSave { onSave(choice); dismiss(); return }
        model.setThumbnail(entry, choice: choice)
        dismiss()
    }
}

/// The editor's video: one muted player that shows a frame (still) or loops a segment (live),
/// with seeks coalesced so scrubbing stays smooth.
@MainActor final class EditorPlayback: ObservableObject {
    let player = AVQueuePlayer()
    @Published private(set) var ready = false
    @Published private(set) var failure: String?
    private(set) var duration = 0.0
    private(set) var aspect = 16.0 / 9
    private(set) var fps = 30.0
    private var file: OpenFile?
    private var source: VideoSource?
    private var looper: AVPlayerLooper?
    private var seeking = false
    private var pendingSeek: Double?
    private var openToken = UUID()

    init() { player.isMuted = true; player.preventsDisplaySleepDuringVideoPlayback = false }

    func open(_ entry: ExplorerEntry, model: AppModel) async {
        let token = UUID(), session = model.presentationID
        openToken = token
        do {
            let opened = try await model.open(entry)
            guard token == openToken, session == model.presentationID, !Task.isCancelled else {
                if let reader = opened.reader { await model.vault.release(reader) }
                return
            }
            file = opened
            guard let made = VideoSource(opened) else { throw FMError.invalidData }
            source = made
            guard let length = await made.duration() else { throw FMError.unsupported("This video does not report its length.") }
            let size = await made.size()
            let track = try? await made.asset.loadTracks(withMediaType: .video).first
            let rate: Float?
            if let track { rate = try? await track.load(.nominalFrameRate) } else { rate = nil }
            guard token == openToken, session == model.presentationID, !Task.isCancelled else { return }
            duration = length
            if let size { aspect = size.width / size.height }
            if let rate, rate > 0 { fps = Double(rate) }
            ready = true
        } catch { if token == openToken, session == model.presentationID, !Task.isCancelled { failure = error.localizedDescription } }
    }
    private func item() -> AVPlayerItem? { source.map { AVPlayerItem(asset: $0.asset) } }

    /// A still frame.
    func show(at seconds: Double) {
        looper?.disableLooping(); looper = nil
        player.pause()
        if player.items().count != 1 || player.currentItem == nil { player.removeAllItems(); if let item = item() { player.insert(item, after: nil) } }
        seek(to: seconds)
    }
    /// The segment, looping without a pause.
    func loop(start: Double, end: Double) {
        guard let item = item(), end > start else { return }
        looper?.disableLooping()
        player.removeAllItems()
        looper = AVPlayerLooper(player: player, templateItem: item,
                                timeRange: CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600), end: CMTime(seconds: end, preferredTimescale: 600)))
        player.play()
    }
    /// While a segment edge is dragged: that frame, paused.
    func scrub(to seconds: Double) {
        if looper != nil { looper?.disableLooping(); looper = nil; player.pause(); player.removeAllItems(); if let item = item() { player.insert(item, after: nil) } }
        seek(to: seconds)
    }
    func seek(to seconds: Double) {
        pendingSeek = seconds
        guard !seeking else { return }
        seeking = true
        let token = openToken
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.openToken == token else { return }
                self.seeking = false
                if let next = self.pendingSeek, next != seconds { self.seek(to: next) } else { self.pendingSeek = nil }
            }
        }
    }
    func frames(at times: [Double], crop: ThumbnailCrop, side: Int) async -> [CGImage] {
        await source?.frames(at: times, crop: crop, side: side, exact: true) ?? []
    }
    func close(model: AppModel) {
        openToken = UUID(); pendingSeek = nil; seeking = false
        looper?.disableLooping(); looper = nil
        player.pause(); player.removeAllItems()
        if let reader = file?.reader { reader.revoke(); Task { await model.vault.release(reader) } }
        file = nil; source = nil; ready = false
    }
}

// MARK: Crop stage

/// The video under a square box. The frame always covers the box (`CropPlacement`).
struct CropStage: UIViewRepresentable {
    var player: AVPlayer? = nil
    var image: UIImage? = nil
    let aspect: Double
    @Binding var placement: CropPlacement
    let interactive: Bool
    func makeUIView(context: Context) -> CropStageView {
        let view = CropStageView()
        view.changed = { placement = $0 }
        return view
    }
    func updateUIView(_ view: CropStageView, context: Context) {
        view.changed = { placement = $0 }
        view.configure(player: player, image: image, aspect: aspect, placement: placement, interactive: interactive)
    }
}

final class CropStageView: UIView, UIGestureRecognizerDelegate {
    private let playerLayer = AVPlayerLayer()
    private let photoLayer = CALayer()
    private weak var scrollHost: UIScrollView?
    private var previousTouchLimit = 0
    private let shade = CAShapeLayer()
    private let frameLine = CAShapeLayer()
    private let grid = CAShapeLayer()
    private var aspect = 16.0 / 9
    private var placement = CropPlacement()
    private var gesturing = 0
    var changed: ((CropPlacement) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        playerLayer.videoGravity = .resize
        layer.addSublayer(playerLayer)
        photoLayer.contentsGravity = .resize
        layer.addSublayer(photoLayer)
        shade.fillRule = .evenOdd
        shade.fillColor = UIColor.black.withAlphaComponent(0.6).cgColor
        layer.addSublayer(shade)
        grid.strokeColor = UIColor.white.withAlphaComponent(0.35).cgColor
        grid.lineWidth = 0.5
        grid.fillColor = nil
        grid.opacity = 0
        layer.addSublayer(grid)
        frameLine.strokeColor = UIColor.white.cgColor
        frameLine.fillColor = nil
        frameLine.lineWidth = 2
        layer.addSublayer(frameLine)
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        pan.minimumNumberOfTouches = 2
        pan.maximumNumberOfTouches = 2
        let reset = UITapGestureRecognizer(target: self, action: #selector(fit))
        reset.numberOfTapsRequired = 2
        reset.numberOfTouchesRequired = 2
        for recognizer in [pinch, pan, reset] as [UIGestureRecognizer] { recognizer.delegate = self; addGestureRecognizer(recognizer) }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { restoreScrollHost() } else { configureScrollHost() }
    }
    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        if superview == nil { restoreScrollHost() } else if window != nil { configureScrollHost() }
    }
    private func configureScrollHost() {
        var ancestor = superview
        while let view = ancestor {
            if let scroll = view as? UIScrollView {
                if scrollHost !== scroll {
                    restoreScrollHost()
                    scrollHost = scroll
                    previousTouchLimit = scroll.panGestureRecognizer.maximumNumberOfTouches
                    scroll.panGestureRecognizer.maximumNumberOfTouches = 1
                }
                return
            }
            ancestor = view.superview
        }
        restoreScrollHost()
    }
    private func restoreScrollHost() {
        if let scroll = scrollHost, scroll.panGestureRecognizer.maximumNumberOfTouches == 1 {
            scroll.panGestureRecognizer.maximumNumberOfTouches = previousTouchLimit
        }
        scrollHost = nil
    }

    func configure(player: AVPlayer?, image: UIImage?, aspect: Double, placement: CropPlacement, interactive: Bool) {
        if playerLayer.player !== player { playerLayer.player = player }
        if let image { photoLayer.contents = image.cgImage } else { photoLayer.contents = nil }
        playerLayer.isHidden = image != nil
        photoLayer.isHidden = image == nil
        isUserInteractionEnabled = interactive
        let aspectChanged = self.aspect != aspect
        self.aspect = aspect
        // A gesture in progress owns the placement; SwiftUI's echo of it is ignored.
        guard gesturing == 0 else { return }
        let clamped = placement.clamped(aspect: aspect)
        guard aspectChanged || clamped != self.placement else { return }
        self.placement = clamped
        setNeedsLayout()
    }

    /// The square box, in the middle with a margin.
    private var box: CGRect {
        let side = (min(bounds.width, bounds.height) * 0.84).rounded()
        return CGRect(x: ((bounds.width - side) / 2).rounded(), y: ((bounds.height - side) / 2).rounded(), width: side, height: side)
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let box = box, size = CropPlacement.size(aspect: aspect, zoom: placement.zoom)
        let width = size.width * box.width, height = size.height * box.width
        let mediaFrame = CGRect(x: box.midX + placement.offsetX * box.width - width / 2, y: box.midY + placement.offsetY * box.width - height / 2, width: width, height: height)
        playerLayer.frame = mediaFrame
        photoLayer.frame = mediaFrame
        let corner = Design.Radius.small
        let outline = UIBezierPath(roundedRect: box, cornerRadius: corner)
        let shadePath = UIBezierPath(rect: bounds); shadePath.append(outline)
        shade.frame = bounds; shade.path = shadePath.cgPath
        frameLine.frame = bounds; frameLine.path = outline.cgPath
        let lines = UIBezierPath()
        for third in [1.0 / 3, 2.0 / 3] {
            lines.move(to: CGPoint(x: box.minX + box.width * third, y: box.minY)); lines.addLine(to: CGPoint(x: box.minX + box.width * third, y: box.maxY))
            lines.move(to: CGPoint(x: box.minX, y: box.minY + box.height * third)); lines.addLine(to: CGPoint(x: box.maxX, y: box.minY + box.height * third))
        }
        grid.frame = bounds; grid.path = lines.cgPath
        CATransaction.commit()
    }
    private func apply(_ next: CropPlacement) {
        placement = next.clamped(aspect: aspect)
        setNeedsLayout(); layoutIfNeeded()
        changed?(placement)
    }
    private func began() {
        if gesturing == 0 { showGrid(true) }
        gesturing += 1
    }
    private func ended() {
        gesturing = max(0, gesturing - 1)
        if gesturing == 0 { showGrid(false) }
    }
    private func showGrid(_ visible: Bool) {
        let fade = CABasicAnimation(keyPath: "opacity"); fade.duration = 0.18
        grid.add(fade, forKey: "fade"); grid.opacity = visible ? 1 : 0
    }
    @objc private func pinched(_ recognizer: UIPinchGestureRecognizer) {
        switch recognizer.state {
        case .began: began(); pinchScale = 1
        case .changed:
            // The point under the fingers stays under them.
            let side = box.width
            let point = recognizer.location(in: self)
            let px = (point.x - box.midX) / side, py = (point.y - box.midY) / side
            let current = placement
            let zoom = min(CropPlacement.maximumZoom, max(1, current.zoom * recognizer.scale / pinchScale))
            let ratio = zoom / current.zoom
            pinchScale = recognizer.scale
            apply(CropPlacement(zoom: zoom, offsetX: (current.offsetX - px) * ratio + px, offsetY: (current.offsetY - py) * ratio + py))
        default: ended()
        }
    }
    private var pinchScale: CGFloat = 1
    private var panBase = CGPoint.zero
    @objc private func panned(_ recognizer: UIPanGestureRecognizer) {
        switch recognizer.state {
        case .began: began(); panBase = .zero
        case .changed:
            let translation = recognizer.translation(in: self)
            let side = box.width
            apply(CropPlacement(zoom: placement.zoom, offsetX: placement.offsetX + (translation.x - panBase.x) / side, offsetY: placement.offsetY + (translation.y - panBase.y) / side))
            panBase = translation
        default: ended()
        }
    }
    @objc private func fit() {
        UIView.animate(withDuration: 0.3, delay: 0, usingSpringWithDamping: 0.9, initialSpringVelocity: 0) { self.apply(CropPlacement()) }
    }
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        // Pinch and two-finger translation compose; the scroll view may not join.
        gestureRecognizer.view === self && other.view === self
    }
}

// MARK: Range slider

/// Two handles on one track: the live segment. Marks show where its frames are.
struct RangeSlider: View {
    @Binding var lower: Double
    @Binding var upper: Double
    let bounds: ClosedRange<Double>
    let minimumGap: Double
    var marks: [Double] = []
    /// The handle being dragged; nil when the fingers lift.
    let editing: (HorizontalEdge?) -> Void
    @State private var dragged: HorizontalEdge?
    private let knob: CGFloat = 28

    var body: some View {
        GeometryReader { geometry in
            let track = max(1, geometry.size.width - knob)
            let span = max(1e-9, bounds.upperBound - bounds.lowerBound)
            let low = bounds.lowerBound, knob = knob
            let x: (Double) -> CGFloat = { value in knob / 2 + CGFloat((value - low) / span) * track }
            ZStack(alignment: .leading) {
                Capsule().fill(Color(uiColor: .tertiarySystemFill)).frame(height: 6).padding(.horizontal, knob / 2)
                Capsule().fill(Design.accent).frame(width: max(0, x(upper) - x(lower)), height: 6).offset(x: x(lower))
                ForEach(Array(marks.enumerated()), id: \.offset) { _, mark in
                    Capsule().fill(Color.white.opacity(0.9)).frame(width: 2, height: 10).offset(x: x(mark) - 1)
                }
                handle(.leading).offset(x: x(lower) - knob / 2)
                    .gesture(drag(.leading, track: track, span: span))
                handle(.trailing).offset(x: x(upper) - knob / 2)
                    .gesture(drag(.trailing, track: track, span: span))
            }
            .frame(height: Design.Size.touch)
        }
        .frame(height: Design.Size.touch)
    }
    private func handle(_ edge: HorizontalEdge) -> some View {
        Circle().fill(.white)
            .shadow(color: .black.opacity(0.25), radius: 3, y: 1)
            .frame(width: knob, height: knob)
            .scaleEffect(dragged == edge ? 1.12 : 1)
            .motion(Design.Motion.quick, value: dragged)
            .frame(width: Design.Size.touch, height: Design.Size.touch).offset(x: (knob - Design.Size.touch) / 2)
            .contentShape(Rectangle())
            .accessibilityElement()
            .accessibilityLabel(edge == .leading ? "Segment start" : "Segment end")
            .accessibilityValue(PlayerTime.text(edge == .leading ? lower : upper))
            .accessibilityAdjustableAction { direction in
                let delta = (direction == .increment ? 1.0 : -1.0) * max(0.1, (bounds.upperBound - bounds.lowerBound) / 100)
                set(edge, (edge == .leading ? lower : upper) + delta)
                editing(nil)
            }
    }
    private func drag(_ edge: HorizontalEdge, track: CGFloat, span: Double) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { value in
                if dragged != edge { dragged = edge; grab = edge == .leading ? lower : upper }
                set(edge, grab + Double(value.translation.width / track) * span)
                editing(edge)
            }
            .onEnded { _ in dragged = nil; editing(nil) }
    }
    @State private var grab = 0.0
    private func set(_ edge: HorizontalEdge, _ value: Double) {
        switch edge {
        case .leading: lower = min(max(bounds.lowerBound, value), upper - minimumGap)
        case .trailing: upper = max(min(bounds.upperBound, value), lower + minimumGap)
        }
    }
}
