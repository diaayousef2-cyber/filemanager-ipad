import SwiftUI
import FileManagerCore

/// Marks drawn on the timeline track, in seconds.
struct TimelineMarks: Equatable {
    var buffered = 0.0
    var chapters: [Double] = []
    var loopStart: Double?
    var loopEnd: Double?
}

struct PrecisionTimeline: UIViewRepresentable {
    var seconds: Double
    var duration: Double
    var marks = TimelineMarks()
    /// A picture's timeline: a small thumb.
    var compact = false
    /// The speed the media plays at now (0 when it does not): the thumb glides between reports.
    var rate = 0.0
    var began: () -> Void
    var changed: (Double, Double) -> Void
    var ended: () -> Void
    func makeUIView(context: Context) -> PrecisionSlider { let slider = PrecisionSlider(); configure(slider); return slider }
    func updateUIView(_ slider: PrecisionSlider, context: Context) { configure(slider) }
    private func configure(_ slider: PrecisionSlider) {
        slider.began = began; slider.changed = changed; slider.ended = ended
        slider.marks = marks
        slider.compact = compact
        slider.setPosition(seconds: seconds, duration: duration, rate: rate)
    }
}

/// The playback timeline: a track with the loaded range, chapters and an A–B loop under it, the
/// played part in the tint and a white thumb. Its own control, not a system slider: the thumb is
/// always exactly where it seeks (a finger moved upward slows the scrub to 25 %, 5 % and 1 %, and
/// the thumb moves at that speed, not with the finger), and once a drag ends it follows the
/// player again — nothing inside can stay "dragged". The player reports its time four times a
/// second; in between, the thumb glides on at the playing speed (a short clip would otherwise
/// move in visible steps), stopping at the loop's end until the turn is reported.
final class PrecisionSlider: UIControl {
    private(set) var duration = 0.0
    var began: (() -> Void)?
    var changed: ((Double, Double) -> Void)?
    var ended: (() -> Void)?
    var marks = TimelineMarks() { didSet { if marks != oldValue { setNeedsLayout() } } }
    var compact = false { didSet { if compact != oldValue { setNeedsLayout() } } }
    /// Where the thumb is, 0…1.
    private var fraction = 0.0
    var value: Double { fraction }
    /// Between `began` and `ended`: every drag that begins also ends, exactly once.
    private var dragging = false
    private var startY = 0.0, lastX = 0.0, position = 0.0, lastRate = 1.0
    private let feedback = UISelectionFeedbackGenerator()
    private let trackLayer = CALayer()
    private let bufferLayer = CALayer()
    private let loopLayer = CALayer()
    private let fillLayer = CALayer()
    private let thumbLayer = CALayer()
    private var chapterLayers: [CALayer] = []
    /// The last reported time, when it came, and the speed: what the glide starts from.
    private var anchor = 0.0, anchoredAt: CFTimeInterval = 0, rate = 0.0
    private var link: CADisplayLink?

    override init(frame: CGRect) {
        super.init(frame: frame)
        tintColor = .systemIndigo
        isAccessibilityElement = true
        accessibilityTraits = .adjustable
        accessibilityLabel = "Playback position"
        accessibilityHint = "Drag upward while scrubbing to slow down. Swipe up or down to seek ten seconds."
        loopLayer.backgroundColor = UIColor.systemYellow.withAlphaComponent(0.55).cgColor
        thumbLayer.backgroundColor = UIColor.white.cgColor
        thumbLayer.shadowColor = UIColor.black.cgColor; thumbLayer.shadowOpacity = 0.4; thumbLayer.shadowRadius = 3; thumbLayer.shadowOffset = CGSize(width: 0, height: 1)
        for sublayer in [loopLayer, trackLayer, bufferLayer, fillLayer] { layer.addSublayer(sublayer) }
        layer.addSublayer(thumbLayer)
        resolveColors()
        // Layer colors do not follow light and dark (or the tint) by themselves.
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (slider: PrecisionSlider, _: UITraitCollection) in slider.resolveColors() }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func tintColorDidChange() { super.tintColorDidChange(); resolveColors() }
    private func resolveColors() {
        let traits = traitCollection
        trackLayer.backgroundColor = UIColor.label.withAlphaComponent(0.22).resolvedColor(with: traits).cgColor
        bufferLayer.backgroundColor = UIColor.label.withAlphaComponent(0.2).resolvedColor(with: traits).cgColor
        fillLayer.backgroundColor = (tintColor ?? .systemIndigo).resolvedColor(with: traits).cgColor
        chapterLayers.forEach { $0.backgroundColor = UIColor.black.withAlphaComponent(0.55).cgColor }
    }

    /// The player's time; while a finger drags, the thumb stays where the finger put it.
    func setPosition(seconds: Double, duration: Double, rate: Double = 0) {
        let length = duration.isFinite && duration > 0 ? duration : 0
        let enabled = length > 0
        if isEnabled != enabled { isEnabled = enabled; if !enabled { finishDrag() } }
        let value = seconds.isFinite ? max(0, seconds) : 0
        if length != self.duration { self.duration = length; setNeedsLayout() }
        // Avoid an Int conversion trap on a malformed extreme media timestamp.
        accessibilityValue = String(format: "%.0f seconds", value)
        let speed = rate.isFinite && rate > 0 && length > 0 ? rate : 0
        // A new report (or speed) starts the glide again from there; a redraw with the same one does not.
        if value != anchor || speed != self.rate { anchor = value; anchoredAt = CACurrentMediaTime(); self.rate = speed }
        // A drag whose finger is gone (its end never came): the thumb follows the player again.
        if dragging, !isTracking { finishDrag() }
        updateLink()
        guard !dragging else { return }
        show(anchor)
    }

    private func show(_ seconds: Double) {
        let next = duration > 0 ? min(1, max(0, seconds / duration)) : 0
        if abs(next - fraction) > 1e-6 { fraction = next; setNeedsLayout() }
    }

    /// Where the media is now, from the last report and the speed — not past the loop's end (the
    /// turn shows with the next report) or the media's.
    private var glided: Double {
        guard rate > 0 else { return anchor }
        var limit = duration
        if let start = marks.loopStart, let end = marks.loopEnd, anchor >= start - 0.05, anchor <= end + 0.05 { limit = min(limit, end) }
        return min(limit, max(anchor, anchor + (CACurrentMediaTime() - anchoredAt) * rate))
    }

    /// Runs only while the media plays, the thumb shows and no finger holds it.
    private func updateLink() {
        let wanted = rate > 0 && !dragging && window != nil && isEnabled && !isHidden
        if wanted, link == nil {
            let link = CADisplayLink(target: TimelineGlide(owner: self), selector: #selector(TimelineGlide.tick(_:)))
            // A picture's small timeline glides at 30 frames a second; the player's at 60.
            link.preferredFrameRateRange = compact ? CAFrameRateRange(minimum: 20, maximum: 30, preferred: 30) : CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            link.add(to: .main, forMode: .common)
            self.link = link
        } else if !wanted, let link {
            link.invalidate(); self.link = nil
        }
    }

    fileprivate func glide() { if !dragging { show(glided) } }

    // MARK: Drawing

    private var thumbSide: CGFloat { compact ? (dragging ? 18 : 12) : (dragging ? 24 : 16) }
    private var trackHeight: CGFloat { dragging ? 6 : 4 }
    /// The thumb's center travels inside the track's ends.
    private var inset: CGFloat { compact ? 6 : 8 }
    private var track: CGRect {
        CGRect(x: bounds.minX + inset, y: bounds.midY - trackHeight / 2, width: max(0, bounds.width - inset * 2), height: trackHeight)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let track = self.track, height = track.height
        func x(_ time: Double) -> CGFloat { track.minX + track.width * CGFloat(duration > 0 ? min(1, max(0, time / duration)) : 0) }
        trackLayer.frame = track; trackLayer.cornerRadius = height / 2
        bufferLayer.frame = CGRect(x: track.minX, y: track.minY, width: max(0, x(marks.buffered) - track.minX), height: height)
        bufferLayer.cornerRadius = height / 2
        let thumbX = track.minX + track.width * CGFloat(fraction)
        fillLayer.frame = CGRect(x: track.minX, y: track.minY, width: max(0, thumbX - track.minX), height: height)
        fillLayer.cornerRadius = height / 2
        if let start = marks.loopStart, duration > 0 {
            let end = marks.loopEnd ?? start
            loopLayer.isHidden = false
            loopLayer.frame = CGRect(x: x(start) - 1, y: track.midY - height * 1.5, width: max(2, x(end) - x(start) + 2), height: height * 3)
            loopLayer.cornerRadius = height
        } else { loopLayer.isHidden = true }
        let chapters = duration > 0 ? marks.chapters.filter { $0 > 0.5 && $0 < duration - 0.5 }.prefix(200) : []
        while chapterLayers.count > chapters.count { chapterLayers.removeLast().removeFromSuperlayer() }
        while chapterLayers.count < chapters.count {
            let mark = CALayer(); mark.backgroundColor = UIColor.black.withAlphaComponent(0.55).cgColor
            layer.insertSublayer(mark, below: thumbLayer); chapterLayers.append(mark)
        }
        for (mark, time) in zip(chapterLayers, chapters) { mark.frame = CGRect(x: x(time) - 1, y: track.midY - height, width: 2, height: height * 2) }
        let side = thumbSide
        thumbLayer.isHidden = !isEnabled
        thumbLayer.frame = CGRect(x: thumbX - side / 2, y: track.midY - side / 2, width: side, height: side)
        thumbLayer.cornerRadius = side / 2
        thumbLayer.shadowPath = UIBezierPath(ovalIn: thumbLayer.bounds).cgPath
    }

    override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: 36) }
    /// A slim track is easy to miss: touches a little above and below it count.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { bounds.insetBy(dx: -6, dy: -14).contains(point) }

    // MARK: Dragging

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        guard duration > 0, isEnabled else { return false }
        let point = touch.location(in: self)
        startY = point.y; lastX = point.x; lastRate = 1
        position = fraction * duration
        dragging = true; feedback.prepare(); began?(); updateLink()
        // Away from the thumb, the thumb goes to the finger first.
        let thumbX = track.minX + track.width * CGFloat(fraction)
        if abs(point.x - thumbX) > 28 {
            position = min(duration, max(0, Double((point.x - track.minX) / max(1, track.width)) * duration))
            fraction = position / duration
            changed?(position, 1)
        }
        setNeedsLayout()
        return true
    }

    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        guard dragging else { return false }
        let point = touch.location(in: self), rate = PrecisionScrub.rate(verticalDistance: startY - point.y)
        position = PrecisionScrub.advance(position: position, delta: point.x - lastX, width: track.width, duration: duration, rate: rate)
        lastX = point.x
        if rate != lastRate { feedback.selectionChanged(); lastRate = rate }
        fraction = duration > 0 ? position / duration : 0
        setNeedsLayout()
        changed?(position, rate)
        return true
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) { finishDrag() }
    override func cancelTracking(with event: UIEvent?) { finishDrag() }
    /// Taken off screen under the finger (the controls hid, the picture went away): UIKit may never
    /// end the tracking, and a drag left open would stop the timeline following the player.
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { finishDrag() }
        updateLink()
    }

    private func finishDrag() {
        guard dragging else { return }
        dragging = false; ended?(); setNeedsLayout()
        // The glide starts again from the next report (the seek's place until then).
        anchor = fraction * duration; anchoredAt = CACurrentMediaTime()
        updateLink()
    }

    override func accessibilityIncrement() { accessibleSeek(10) }
    override func accessibilityDecrement() { accessibleSeek(-10) }
    private func accessibleSeek(_ delta: Double) {
        guard duration > 0 else { return }
        began?()
        let target = min(duration, max(0, fraction * duration + delta))
        fraction = target / duration; setNeedsLayout()
        changed?(target, 1); ended?()
    }
}

/// The display link's target: weak, so the link never keeps a timeline alive.
private final class TimelineGlide: NSObject {
    weak var owner: PrecisionSlider?
    init(owner: PrecisionSlider) { self.owner = owner }
    @MainActor @objc func tick(_ link: CADisplayLink) {
        if let owner { owner.glide() } else { link.invalidate() }
    }
}
