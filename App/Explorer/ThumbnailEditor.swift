import SwiftUI
import UIKit.UIGestureRecognizerSubclass
import AVFoundation
import FileManagerCore

/// An editor can modify the source file or choose artwork for an independent
/// owner. Even an unchanged/default frame must bind a newly selected cover.
enum ThumbnailEdit {
    static func unchanged(_ first: ThumbnailChoice?, _ second: ThumbnailChoice?) -> Bool {
        switch (first, second) {
        case (nil, nil): return true
        case let (.some(a), .some(b)): return a.samePresentation(as: b)
        default: return false
        }
    }

    static func crop(_ placement: CropPlacement, previous: ThumbnailCrop?, aspect: Double, matte: ThumbnailCrop.Matte = .adaptive) -> ThumbnailCrop? {
        let position = placement.clamped(aspect: aspect)
        // A round-trip through the editor's geometry can differ by a few ULPs;
        // opening and saving without moving must preserve the original bytes.
        if position == CropPlacement(crop: previous, aspect: aspect), previous?.padded != true || previous?.matte == matte { return previous }
        guard position != CropPlacement() else { return nil }
        return position.crop(aspect: aspect, matte: position.zoom < 1 ? matte : .adaptive)
    }

    static func commit(_ proposed: ThumbnailChoice?, previous: ThumbnailChoice?,
                       owner: ((ThumbnailChoice?) -> Void)?, write: (ThumbnailChoice?) -> Void) {
        let same = unchanged(proposed, previous)
        if let owner { owner(same ? previous : proposed) }
        else if !same { write(proposed) }
    }
}

/// A video's thumbnail: automatic (a still a moment in, middle square), a still frame, or a live
/// loop of a few frames from a segment. A square box shows what the tile will show: pinch to zoom
/// and drag with two fingers; a two-finger double tap resets the crop. A single finger scrolls. Save
/// stores the choice with the file and drops the images rendered for the old one.
struct ThumbnailEditor: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let entry: ExplorerEntry
    var onSave: ((ThumbnailChoice?) -> Void)? = nil
    @Environment(\.scenePhase) private var phase
    @StateObject private var playback = ThumbnailEditorSource()
    @State private var preview: EditorPictures?
    @State private var drawnPlan: PreviewPlan?
    @State private var matte = ThumbnailCrop.Matte.adaptive
    @State private var stageVisible = true
    @State private var mode = Mode.automatic
    @State private var still = 0.0
    @State private var start = 0.0
    @State private var end = 4.0
    @State private var countText = "5"
    @State private var placement = CropPlacement()
    @State private var scrubTime: Double?
    @State private var strip: FrameSet?
    @State private var stripMaking = false
    @State private var configured = false
    @State private var openedScope: ExplorerPresentationScope?
    private var canSave: Bool {
        guard configured, playback.ready, drawnPlan == previewPlan, preview != nil, openedScope?.permitsInteraction(in: model) == true else { return false }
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
                    if mode != .automatic {
                        ThumbnailFramingControls(placement: $placement, matte: $matte, aspect: playback.aspect)
                    }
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
            .scrollBounceBehavior(.always, axes: .vertical)
            .scrollDismissesKeyboard(.interactively)
            .background(Design.canvas)
            .appNavigationTitle("Thumbnail")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save", action: save).fontWeight(.semibold).disabled(!canSave) }
                ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("Done") { countFocused = false } }
            }
        }
        .presentationDetents([.large])
        .presentationSizing(.page)
        .presentationContentInteraction(.scrolls)
        .presentationDragIndicator(.visible)
        .task { await open() }
        .task(id: previewPlan) { await loadPreview(previewPlan) }
        .task(id: stripKey) { await makeStrip() }
        .onChange(of: mode) { _, next in
            scrubTime = nil
            if next == .automatic { placement = CropPlacement() }
        }
        .onChange(of: countFocused) { _, focused in if !focused { countText = String(count) } }
        .onDisappear { configured = false; preview = nil; drawnPlan = nil; strip = nil; playback.close(model: model) }
    }

    // MARK: Stage

    private var stage: some View {
        ZStack {
            Color.black
            if playback.ready {
                if let preview {
                    ThumbnailCropStage(pictures: preview, aspect: playback.aspect, placement: $placement, matte: matte, interactive: mode != .automatic, animates: stageVisible && phase == .active)
                } else if drawnPlan == previewPlan, previewPlan != .off {
                    ContentUnavailableView("Frame unavailable", systemImage: "film", description: Text("Try another frame.")).foregroundStyle(.white)
                } else { ProgressView().tint(.white) }
            } else if let failure = playback.failure {
                ContentUnavailableView("Can’t Open the Video", systemImage: "film", description: Text(failure)).foregroundStyle(.white)
            } else {
                ProgressView().tint(.white)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: Design.Radius.panel, style: .continuous))
        .accessibilityElement(children: .ignore)
        .onScrollVisibilityChange(threshold: 0.02) { stageVisible = $0 }
        .accessibilityLabel("Thumbnail preview").accessibilityIdentifier("thumbnail.preview")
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
                Slider(value: $still, in: 0...max(0.01, playback.duration - LiveFramePlan.tail)) { Text("Frame") }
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
        still = target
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
                switch edge {
                case .leading?: scrubTime = start
                case .trailing?: scrubTime = end
                case nil: scrubTime = nil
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
                if let strip { FlipbookView(frames: strip) }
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
                            if let strip, strip.frames.indices.contains(index) { Image(decorative: strip.frames[index], scale: 1).resizable().scaledToFill() }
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
    private enum PreviewPlan: Equatable {
        case off, still(Double), loop(start: Double, end: Double, count: Int)
    }
    private var previewPlan: PreviewPlan {
        guard configured, playback.ready, phase == .active, openedScope?.permitsInteraction(in: model) == true else { return .off }
        switch mode {
        case .automatic: return .still(ThumbnailPlan.defaultStillTime(duration: playback.duration))
        case .still: return .still(still)
        case .live:
            if let scrubTime { return .still(ThumbnailPlan.stillTime(scrubTime, duration: playback.duration)) }
            return .loop(start: start, end: end, count: count)
        }
    }
    private func loadPreview(_ request: PreviewPlan) async {
        guard request == previewPlan else { return }
        guard request != .off else { preview = nil; drawnPlan = nil; strip = nil; return }
        let moments: [Double], interval: Double
        switch request {
        case .off: return
        case let .still(t): moments = [t]; interval = 1
        case let .loop(start, end, count):
            moments = LiveFramePlan.times(start: start, end: end, count: count, duration: playback.duration)
            interval = LiveFramePlan.interval(start: start, end: end, count: count)
        }
        // Coalesce slider movement without reopening the asset or seeking a second decoder.
        if preview != nil { try? await Task.sleep(for: .milliseconds(40)) }
        guard !Task.isCancelled else { return }
        let raw = await playback.frames(at: moments)
        guard !Task.isCancelled, request == previewPlan else { return }
        let next = try? await BackgroundWork.run { EditorPictures(raw, interval: interval) }
        guard !Task.isCancelled, request == previewPlan else { return }
        preview = next; drawnPlan = request
    }

    private struct StripKey: Equatable {
        let frames: ObjectIdentifier?; let placement: CropPlacement; let matte: ThumbnailCrop.Matte
    }
    private var stripKey: StripKey? {
        guard let preview, preview.frames.count > 1 else { return nil }
        return StripKey(frames: ObjectIdentifier(preview), placement: placement, matte: matte)
    }
    private func makeStrip() async {
        guard let preview, preview.frames.count > 1 else { strip = nil; stripMaking = false; return }
        stripMaking = true
        try? await Task.sleep(for: .milliseconds(180))
        guard !Task.isCancelled else { return }
        let crop = placement.crop(aspect: playback.aspect, matte: matte)
        let next = try? await BackgroundWork.run { () -> FrameSet? in
            var output: [CGImage] = []; output.reserveCapacity(preview.frames.count)
            for (index, frame) in preview.frames.enumerated() {
                guard !Task.isCancelled, let square = SquareRenderer.render(frame, crop: crop, side: 168, edges: preview.edges[index]) else { return nil }
                output.append(square)
            }
            return FrameSet(frames: output, interval: preview.interval)
        }
        guard !Task.isCancelled else { return }
        strip = next; stripMaking = false
    }

    // MARK: Opening and saving

    private func open() async {
        let scope = ExplorerPresentationScope.current(model)
        guard scope.permitsInteraction(in: model) else { return }
        openedScope = scope
        await playback.open(entry, model: model)
        guard !Task.isCancelled, playback.ready, scope.permitsInteraction(in: model) else { return }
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
        matte = choice?.crop?.matte ?? .adaptive
        configured = true
    }
    private func save() {
        guard canSave else { return }
        countFocused = false
        let crop = ThumbnailEdit.crop(placement, previous: entry.thumbnail?.crop, aspect: playback.aspect, matte: matte)
        let choice: ThumbnailChoice?
        switch mode {
        case .automatic: choice = nil
        case .still: choice = .still(at: max(0, still), crop: crop)
        case .live: choice = ThumbnailChoice(mode: .live, start: start, end: end, frames: count, crop: crop)
        }
        ThumbnailEdit.commit(choice, previous: entry.thumbnail, owner: onSave) { model.setThumbnail(entry, choice: $0) }
        dismiss()
    }
}

/// Metadata and one seekable source for the selected preview moments.
@MainActor final class ThumbnailEditorSource: ObservableObject {
    @Published private(set) var ready = false
    @Published private(set) var failure: String?
    private(set) var duration = 0.0
    private(set) var aspect = 16.0 / 9
    private(set) var fps = 30.0
    private var file: OpenFile?
    private var source: VideoSource?
    private var openToken = UUID()

    func open(_ entry: ExplorerEntry, model: AppModel) async {
        let token = UUID(), session = model.presentationID
        openToken = token; failure = nil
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
        } catch {
            guard token == openToken else { return }
            close(model: model)
            if session == model.presentationID, !Task.isCancelled { failure = error.localizedDescription }
        }
    }
    func frames(at times: [Double]) async -> [CGImage] { await source?.previewFrames(at: times) ?? [] }
    func close(model: AppModel) {
        openToken = UUID()
        if let reader = file?.reader { reader.revoke(); Task { await model.vault.release(reader) } }
        file = nil; source = nil; ready = false
    }
}

// MARK: Crop stage

/// Both photo and video previews use the exact same upright frames and edge
/// profile as the saved image. No AVPlayer layer is left running behind a strip.
final class EditorPictures: @unchecked Sendable {
    let frames: [CGImage]
    let edges: [ThumbnailEdges?]
    let interval: Double
    init?(_ frames: [CGImage], interval: Double = 1) {
        guard !frames.isEmpty, !Task.isCancelled else { return nil }
        var profiles: [ThumbnailEdges?] = []; profiles.reserveCapacity(frames.count)
        for frame in frames {
            guard !Task.isCancelled else { return nil }
            profiles.append(ThumbnailEdges(frame))
        }
        self.frames = frames; edges = profiles; self.interval = interval
    }
}

struct ThumbnailFramingControls: View {
    @Binding var placement: CropPlacement
    @Binding var matte: ThumbnailCrop.Matte
    let aspect: Double
    var body: some View {
        VStack(spacing: Design.Space.s) {
            HStack {
                Button("Fit Entire Frame", systemImage: "arrow.down.right.and.arrow.up.left") {
                    placement = CropPlacement(zoom: CropPlacement.minimumZoom(aspect: aspect))
                }
                Button("Fill Square", systemImage: "arrow.up.left.and.arrow.down.right") { placement = CropPlacement() }
            }.buttonStyle(.bordered)
            Picker("Empty space", selection: $matte) {
                Text("Match Edges").tag(ThumbnailCrop.Matte.adaptive)
                Text("Black Bars").tag(ThumbnailCrop.Matte.black)
            }.pickerStyle(.segmented).disabled(placement.zoom >= 1).accessibilityLabel("Thumbnail background")
        }
    }
}

struct ThumbnailCropStage: UIViewRepresentable {
    let pictures: EditorPictures
    let aspect: Double
    @Binding var placement: CropPlacement
    let matte: ThumbnailCrop.Matte
    let interactive: Bool
    var animates = true
    func makeUIView(context: Context) -> CropStageView { CropStageView() }
    func updateUIView(_ view: CropStageView, context: Context) {
        view.changed = { placement = $0 }
        view.configure(pictures: pictures, aspect: aspect, placement: placement, matte: matte, interactive: interactive, animates: animates)
    }
    static func dismantleUIView(_ view: CropStageView, coordinator: Void) { view.detachGestures() }
}

/// Render-only: a single finger hits the ScrollView's actual content, not a
/// representable intercepting touches. Our two-touch recognizers live on that
/// same ancestor, scoped to the preview. Elsewhere its normal gestures are intact.
final class CropStageView: UIView, UIGestureRecognizerDelegate {
    private let photo = CALayer(), firstBand = CALayer(), lastBand = CALayer()
    private let shade = CAShapeLayer(), outline = CAShapeLayer(), grid = CAShapeLayer()
    private var pictures: EditorPictures?, animationStart = 0.0
    private var aspect = 1.0, placement = CropPlacement(), matte = ThumbnailCrop.Matte.adaptive
    private var hasBands = false, interactive = false, animates = true
    private var drawnBounds: CGRect?
    private weak var scrollHost: UIScrollView?
    private var suspendedPan = false
    private var editing = false
    private var initial = CropPlacement(), startPoint = CGPoint.zero
    private var startDistance: CGFloat = 0
    private lazy var transformGesture: CropTransformGesture = {
        let g = CropTransformGesture(target: self, action: #selector(transform(_:)))
        g.onClaim = { [weak self] in self?.suspendScroll() }
        g.onReset = { [weak self] in self?.resumeScroll() }
        g.cancelsTouchesInView = false; g.delaysTouchesBegan = false; g.delaysTouchesEnded = false
        g.delegate = self
        return g
    }()
    private lazy var resetGesture: UITapGestureRecognizer = {
        let g = UITapGestureRecognizer(target: self, action: #selector(resetCrop))
        g.numberOfTapsRequired = 2; g.numberOfTouchesRequired = 2
        g.cancelsTouchesInView = false; g.delaysTouchesBegan = false; g.delaysTouchesEnded = false; g.delegate = self
        return g
    }()
    var changed: ((CropPlacement) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false; backgroundColor = .black; clipsToBounds = true
        for item in [firstBand, lastBand, photo] {
            item.contentsGravity = .resize; item.magnificationFilter = .linear
            layer.addSublayer(item)
        }
        shade.fillRule = .evenOdd; shade.fillColor = UIColor.black.withAlphaComponent(0.6).cgColor
        grid.strokeColor = UIColor.white.withAlphaComponent(0.35).cgColor; grid.lineWidth = 0.5; grid.fillColor = nil; grid.opacity = 0
        outline.strokeColor = UIColor.white.cgColor; outline.fillColor = nil; outline.lineWidth = 1.5
        for item in [shade, grid, outline] { layer.addSublayer(item) }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func didMoveToWindow() {
        super.didMoveToWindow(); bindScrollHost()
        updateFrames()
    }
    override func didMoveToSuperview() { super.didMoveToSuperview(); bindScrollHost() }
    private func bindScrollHost() {
        var ancestor: UIView? = window != nil && interactive ? superview : nil
        while let node = ancestor, !(node is UIScrollView) { ancestor = node.superview }
        let next = ancestor as? UIScrollView
        guard scrollHost !== next else { return }
        detachGestures()
        guard let next else { return }
        scrollHost = next
        next.addGestureRecognizer(transformGesture); next.addGestureRecognizer(resetGesture)
    }
    func detachGestures() {
        resumeScroll()
        scrollHost?.removeGestureRecognizer(transformGesture); scrollHost?.removeGestureRecognizer(resetGesture)
        scrollHost = nil; editing = false; grid.opacity = 0
    }
    private func suspendScroll() {
        guard let scroll = scrollHost, scroll.panGestureRecognizer.isEnabled else { return }
        if scroll.isDecelerating { scroll.setContentOffset(scroll.contentOffset, animated: false) }
        suspendedPan = true; scroll.panGestureRecognizer.isEnabled = false
    }
    private func resumeScroll() {
        if suspendedPan { scrollHost?.panGestureRecognizer.isEnabled = true; suspendedPan = false }
    }
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        interactive && window != nil && touch.type == .direct && bounds.contains(touch.location(in: self))
    }
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    func configure(pictures: EditorPictures?, aspect: Double, placement: CropPlacement, matte: ThumbnailCrop.Matte, interactive: Bool, animates: Bool = true) {
        let newPictures = self.pictures !== pictures || self.animates != animates
        self.animates = animates
        self.pictures = pictures; self.aspect = aspect; self.matte = matte; self.interactive = interactive
        if !editing { self.placement = placement.clamped(aspect: aspect) }
        bindScrollHost()
        if newPictures { updateFrames() }
        setNeedsLayout()
    }
    private func display(_ frames: [CGImage], on target: CALayer) {
        target.removeAnimation(forKey: "frames")
        target.contents = frames.first
        guard animates, frames.count > 1, let pictures, window != nil else { return }
        let flip = CAKeyframeAnimation(keyPath: "contents")
        flip.values = frames; flip.calculationMode = .discrete
        flip.duration = pictures.interval * Double(frames.count); flip.repeatCount = .infinity
        flip.beginTime = animationStart
        target.add(flip, forKey: "frames")
    }
    private func updateFrames() {
        animationStart = CACurrentMediaTime()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        display(pictures?.frames ?? [], on: photo)
        hasBands = false; display([], on: firstBand); display([], on: lastBand)
        CATransaction.commit()
        setNeedsLayout()
    }
    private var box: CGRect {
        let side = (min(bounds.width, bounds.height) * 0.84).rounded()
        return CGRect(x: ((bounds.width - side) / 2).rounded(), y: ((bounds.height - side) / 2).rounded(), width: side, height: side)
    }
    override func layoutSubviews() {
        super.layoutSubviews(); bindScrollHost()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let box = box, size = CropPlacement.size(aspect: aspect, zoom: placement.zoom)
        let w = size.width * box.width, h = size.height * box.width
        let media = CGRect(x: box.midX + placement.offsetX * box.width - w / 2,
                           y: box.midY + placement.offsetY * box.width - h / 2, width: w, height: h)
        photo.frame = media
        let show = placement.zoom < 1 && matte == .adaptive
        if hasBands != show {
            hasBands = show
            let first = show ? pictures?.edges.compactMap { $0?.first } ?? [] : []
            let last = show ? pictures?.edges.compactMap { $0?.last } ?? [] : []
            // A missing profile uses black; never put different-length sequences out of phase.
            display(first.count == pictures?.frames.count ? first : [], on: firstBand)
            display(last.count == pictures?.frames.count ? last : [], on: lastBand)
        }
        let (a, b) = ThumbnailEdges.bands(media: media, canvas: box, horizontal: aspect >= 1)
        firstBand.frame = a; lastBand.frame = b
        guard bounds != drawnBounds else { return }
        drawnBounds = bounds
        let path = UIBezierPath(rect: box)
        let outside = UIBezierPath(rect: bounds); outside.append(path)
        shade.frame = bounds; shade.path = outside.cgPath
        outline.frame = bounds; outline.path = path.cgPath
        let lines = UIBezierPath()
        for fraction in [1.0 / 3, 2.0 / 3] {
            let x = box.minX + box.width * fraction, y = box.minY + box.height * fraction
            lines.move(to: CGPoint(x: x, y: box.minY)); lines.addLine(to: CGPoint(x: x, y: box.maxY))
            lines.move(to: CGPoint(x: box.minX, y: y)); lines.addLine(to: CGPoint(x: box.maxX, y: y))
        }
        grid.frame = bounds; grid.path = lines.cgPath
    }
    private func apply(_ new: CropPlacement) {
        let value = new.clamped(aspect: aspect)
        guard placement != value else { return }
        placement = value; setNeedsLayout(); layoutIfNeeded(); changed?(value)
    }
    @objc private func transform(_ g: CropTransformGesture) {
        let side = box.width
        switch g.state {
        case .began:
            guard side > 0 else { return }
            editing = true
            let point = convert(g.midpoint, from: g.view)
            startPoint = CGPoint(x: (point.x - box.midX) / side, y: (point.y - box.midY) / side)
            startDistance = max(1, g.distance); initial = placement
            grid.opacity = 1
        case .changed:
            guard editing, side > 0 else { return }
            let point = convert(g.midpoint, from: g.view)
            let x = (point.x - box.midX) / side, y = (point.y - box.midY) / side
            let zoom = min(CropPlacement.maximumZoom, max(CropPlacement.minimumZoom(aspect: aspect), initial.zoom * g.distance / startDistance))
            let ratio = zoom / initial.zoom
            apply(CropPlacement(zoom: zoom, offsetX: (initial.offsetX - startPoint.x) * ratio + x,
                                offsetY: (initial.offsetY - startPoint.y) * ratio + y))
        default:
            editing = false; resumeScroll(); grid.opacity = 0
        }
    }
    @objc private func resetCrop() {
        apply(CropPlacement())
    }
}

/// Does not claim the first touch, even when it moves; unlike a child pan
/// recognizer this cannot delay a single-finger scroll over an image. The
/// second fingertip immediately owns crop until lift or cancellation.
final class CropTransformGesture: UIGestureRecognizer {
    private var first: UITouch?, second: UITouch?
    private var claimed = false
    var onClaim: (() -> Void)?, onReset: (() -> Void)?
    private(set) var midpoint = CGPoint.zero
    private(set) var distance: CGFloat = 0
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        guard !claimed else { return }
        for touch in touches {
            if first == nil { first = touch }
            else if second == nil { second = touch }
            else { state = state == .possible ? .failed : .cancelled; return }
        }
        if first != nil, second != nil { claimed = true; onClaim?(); measure(); state = .began }
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        if claimed, first != nil, second != nil, state == .began || state == .changed { measure(); state = .changed }
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        if let first, touches.contains(first) { self.first = nil }
        if let second, touches.contains(second) { self.second = nil }
        // A remaining fingertip cannot suddenly drag the sheet after a pinch.
        if first == nil && second == nil { state = claimed ? .ended : .failed }
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { super.touchesCancelled(touches, with: event); state = state == .possible ? .failed : .cancelled }
    override func canPrevent(_ other: UIGestureRecognizer) -> Bool {
        if other === (view as? UIScrollView)?.panGestureRecognizer { return false }
        return super.canPrevent(other)
    }
    override func canBePrevented(by other: UIGestureRecognizer) -> Bool {
        if other === (view as? UIScrollView)?.panGestureRecognizer { return false }
        return super.canBePrevented(by: other)
    }
    override func reset() { super.reset(); if claimed { onReset?() }; first = nil; second = nil; claimed = false; distance = 0 }
    private func measure() {
        guard let first, let second else { return }
        let a = first.location(in: view), b = second.location(in: view)
        midpoint = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2); distance = hypot(a.x - b.x, a.y - b.y)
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
