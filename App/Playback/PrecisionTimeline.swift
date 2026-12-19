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
    var began: () -> Void
    var changed: (Double, Double) -> Void
    var ended: () -> Void
    func makeUIView(context: Context) -> PrecisionSlider { let slider = PrecisionSlider(); configure(slider); return slider }
    func updateUIView(_ slider: PrecisionSlider, context: Context) { configure(slider) }
    private func configure(_ slider: PrecisionSlider) {
        slider.setPosition(seconds: seconds, duration: duration)
        slider.marks = marks
        slider.compact = compact
        slider.began = began; slider.changed = changed; slider.ended = ended
    }
}

/// A slider that slows down when the finger moves up (25 %, 5 %, 1 %), with the loaded range,
/// chapters and an A–B loop drawn under its track.
final class PrecisionSlider: UISlider {
    var duration = 0.0
    var began: (() -> Void)?
    var changed: ((Double, Double) -> Void)?
    var ended: (() -> Void)?
    var marks = TimelineMarks() { didSet { if marks != oldValue { setNeedsLayout() } } }
    var compact = false { didSet { if compact != oldValue { updateThumb() } } }
    private var startY = 0.0, lastX = 0.0, position = 0.0, lastRate = 1.0
    private let feedback = UISelectionFeedbackGenerator()
    private let bufferLayer = CALayer()
    private let loopLayer = CALayer()
    private var chapterLayers: [CALayer] = []
    override init(frame: CGRect) {
        super.init(frame: frame); tintColor = .systemIndigo
        maximumTrackTintColor = UIColor.label.withAlphaComponent(0.22)
        updateThumb()
        accessibilityLabel = "Playback position"
        accessibilityHint = "Drag upward while scrubbing to slow down. Swipe up or down to seek ten seconds."
        bufferLayer.backgroundColor = UIColor.label.withAlphaComponent(0.2).cgColor
        loopLayer.backgroundColor = UIColor.systemYellow.withAlphaComponent(0.55).cgColor
        layer.insertSublayer(bufferLayer, at: 0); layer.insertSublayer(loopLayer, at: 0)
        // Layer colors do not follow light and dark by themselves.
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (slider: PrecisionSlider, _: UITraitCollection) in
            slider.bufferLayer.backgroundColor = UIColor.label.withAlphaComponent(0.2).resolvedColor(with: slider.traitCollection).cgColor
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    /// A slim track that thickens while dragged, and a small white thumb that grows under the finger.
    override func trackRect(forBounds bounds: CGRect) -> CGRect {
        let height: CGFloat = isTracking ? 6 : 4
        return CGRect(x: bounds.minX + 2, y: bounds.midY - height / 2, width: max(0, bounds.width - 4), height: height)
    }
    private func updateThumb() {
        setThumbImage(Self.thumb(compact ? 12 : 16), for: .normal)
        setThumbImage(Self.thumb(compact ? 18 : 24), for: .highlighted)
    }
    private static func thumb(_ side: CGFloat) -> UIImage {
        let pad: CGFloat = 4
        return UIGraphicsImageRenderer(size: CGSize(width: side + pad * 2, height: side + pad * 2)).image { context in
            context.cgContext.setShadow(offset: CGSize(width: 0, height: 1), blur: 3, color: UIColor.black.withAlphaComponent(0.4).cgColor)
            UIColor.white.setFill()
            context.cgContext.fillEllipse(in: CGRect(x: pad, y: pad, width: side, height: side))
        }
    }
    func setPosition(seconds: Double, duration: Double) {
        self.duration = duration.isFinite && duration > 0 ? duration : 0
        let position = seconds.isFinite ? max(0, seconds) : 0
        if !isTracking { value = Float(self.duration > 0 ? min(1, max(0, position / self.duration)) : 0) }
        isEnabled = self.duration > 0
        // Avoid an Int conversion trap on a malformed extreme media timestamp.
        accessibilityValue = String(format: "%.0f seconds", position)
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        let track = trackRect(forBounds: bounds)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        func x(_ time: Double) -> CGFloat { track.minX + track.width * CGFloat(duration > 0 ? min(1, max(0, time / duration)) : 0) }
        let height = max(2, track.height)
        bufferLayer.frame = CGRect(x: track.minX, y: track.midY - height / 2, width: max(0, x(marks.buffered) - track.minX), height: height)
        bufferLayer.cornerRadius = height / 2
        if let start = marks.loopStart {
            let end = marks.loopEnd ?? start
            loopLayer.isHidden = false
            loopLayer.frame = CGRect(x: x(start) - 1, y: track.midY - height * 1.5, width: max(2, x(end) - x(start) + 2), height: height * 3)
            loopLayer.cornerRadius = height
        } else { loopLayer.isHidden = true }
        let chapters = duration > 0 ? marks.chapters.filter { $0 > 0.5 && $0 < duration - 0.5 }.prefix(200) : []
        while chapterLayers.count > chapters.count { chapterLayers.removeLast().removeFromSuperlayer() }
        while chapterLayers.count < chapters.count {
            let mark = CALayer(); mark.backgroundColor = UIColor.black.withAlphaComponent(0.55).cgColor
            layer.addSublayer(mark); chapterLayers.append(mark)
        }
        for (mark, time) in zip(chapterLayers, chapters) { mark.frame = CGRect(x: x(time) - 1, y: track.midY - height, width: 2, height: height * 2) }
    }
    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        guard duration > 0 else { return false }
        let point = touch.location(in: self)
        startY = point.y; lastX = point.x; lastRate = 1
        position = Double(value) * duration; feedback.prepare(); scrubbing = true; began?()
        let thumb = thumbRect(forBounds: bounds, trackRect: trackRect(forBounds: bounds), value: value)
        if abs(point.x - thumb.midX) > 28 {
            let track = trackRect(forBounds: bounds)
            position = min(duration, max(0, Double((point.x - track.minX) / max(1, track.width)) * duration))
            value = Float(position / duration); changed?(position, 1)
        }
        return true
    }
    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        let point = touch.location(in: self), rate = PrecisionScrub.rate(verticalDistance: startY - point.y)
        position = PrecisionScrub.advance(position: position, delta: point.x - lastX, width: trackRect(forBounds: bounds).width, duration: duration, rate: rate)
        lastX = point.x
        if rate != lastRate { feedback.selectionChanged(); lastRate = rate }
        value = Float(position / duration); changed?(position, rate); return true
    }
    /// True between `began` and `ended`: every scrub that begins also ends, exactly once.
    private var scrubbing = false
    override func endTracking(_ touch: UITouch?, with event: UIEvent?) { finishScrub() }
    override func cancelTracking(with event: UIEvent?) { finishScrub() }
    /// Taken off screen under the finger (the controls hid, the picture went away): UIKit may never
    /// end the tracking, and a scrub left open would stop the timeline following the player.
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { finishScrub() }
    }
    private func finishScrub() {
        guard scrubbing else { return }
        scrubbing = false; ended?(); setNeedsLayout()
    }

    override func accessibilityIncrement() { accessibleSeek(10) }
    override func accessibilityDecrement() { accessibleSeek(-10) }
    private func accessibleSeek(_ delta: Double) {
        began?(); let target = min(duration, max(0, Double(value) * duration + delta)); value = Float(duration > 0 ? target / duration : 0); changed?(target, 1); ended?()
    }
}
