import SwiftUI
import UIKit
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
    /// It lies over a film: white on dark, which is readable whatever the film shows and whatever accent was chosen.
    var overPicture = false
    /// The speed the media plays at now (0 when it does not): the thumb glides between reports.
    var rate = 0.0
    var sample: (() -> Double)?
    var began: () -> Void
    var changed: (Double, Double) -> Void
    var ended: () -> Void
    func makeUIView(context: Context) -> PrecisionSlider { let slider = PrecisionSlider(); configure(slider); return slider }
    func updateUIView(_ slider: PrecisionSlider, context: Context) { configure(slider) }
    private func configure(_ slider: PrecisionSlider) {
        slider.began = began; slider.changed = changed; slider.ended = ended
        slider.sample = sample
        slider.marks = marks
        slider.compact = compact
        slider.overPicture = overPicture
        slider.tintColor = Design.uiAccent
        slider.setPosition(seconds: seconds, duration: duration, rate: rate)
    }
}

/// The playback timeline: a track with the loaded range, chapters and an A–B loop under it, the
/// played part in the tint and a white thumb. Its own control, not a system slider: the thumb is
/// always exactly where it seeks (a finger moved upward slows the scrub to 25 %, 5 % and 1 %, and
/// the thumb moves at that speed, not with the finger), and once a drag ends it follows the
/// player again. Only a visible, playing slider samples the decoder between reports.
final class PrecisionSlider: UIControl {
    private(set) var duration = 0.0
    var began: (() -> Void)?
    var changed: ((Double, Double) -> Void)?
    var ended: (() -> Void)?
    var marks = TimelineMarks() { didSet { if marks != oldValue { setNeedsLayout() } } }
    var compact = false { didSet { if compact != oldValue { setNeedsLayout() } } }
    var overPicture = false { didSet { if overPicture != oldValue { resolveColors() } } }
    /// Where the thumb is, 0…1.
    private var fraction = 0.0
    var value: Double { fraction }
    /// Between `began` and `ended`: every drag that begins also ends, exactly once.
    private var dragging = false
    private var startY = 0.0, lastX = 0.0, position = 0.0, lastRate = 1.0
    private let trackLayer = CALayer()
    private let bufferLayer = CALayer()
    private let loopLayer = CALayer()
    private let fillLayer = CALayer()
    private let thumbLayer = CALayer()
    private var chapterLayers: [CALayer] = []
    var sample: (() -> Double)?
    private var rate = 0.0
    private var link: CADisplayLink?
    private var refreshRate: Float = 0
    private var described = -1
    override var isHidden: Bool { didSet { if isHidden != oldValue { updateLink() } } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        tintColor = Design.uiAccent
        isAccessibilityElement = true
        accessibilityTraits = .adjustable
        accessibilityLabel = "Playback position"
        accessibilityIdentifier = "player.position"
        accessibilityHint = "Drag upward while scrubbing to slow down. Swipe up or down to seek ten seconds."
        loopLayer.backgroundColor = UIColor.systemYellow.withAlphaComponent(0.55).cgColor
        thumbLayer.backgroundColor = UIColor.white.cgColor
        thumbLayer.shadowColor = UIColor.black.cgColor; thumbLayer.shadowOpacity = 0.4; thumbLayer.shadowRadius = 3; thumbLayer.shadowOffset = CGSize(width: 0, height: 1)
        for sublayer in [loopLayer, trackLayer, bufferLayer, fillLayer] { layer.addSublayer(sublayer) }
        layer.addSublayer(thumbLayer)
        resolveColors()
        // Layer colors do not follow light and dark (or the tint) by themselves.
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (slider: PrecisionSlider, _: UITraitCollection) in slider.resolveColors() }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func tintColorDidChange() { super.tintColorDidChange(); resolveColors() }
    private func resolveColors() {
        let traits = traitCollection, strong = traits.accessibilityContrast == .high
        if overPicture {
            trackLayer.backgroundColor = UIColor.black.withAlphaComponent(strong ? 0.85 : 0.5).cgColor
            bufferLayer.backgroundColor = UIColor.white.withAlphaComponent(strong ? 0.3 : 0.26).cgColor
            fillLayer.backgroundColor = UIColor.white.cgColor
        } else {
            trackLayer.backgroundColor = UIColor.label.withAlphaComponent(strong ? 0.35 : 0.22).resolvedColor(with: traits).cgColor
            bufferLayer.backgroundColor = UIColor.label.withAlphaComponent(strong ? 0.15 : 0.2).resolvedColor(with: traits).cgColor
            fillLayer.backgroundColor = tintColor.resolvedColor(with: traits).cgColor
        }
        trackLayer.borderColor = UIColor.white.withAlphaComponent(0.7).cgColor; trackLayer.borderWidth = overPicture && strong ? 0.5 : 0
        chapterLayers.forEach { $0.backgroundColor = UIColor.black.withAlphaComponent(0.55).cgColor }
    }

    /// The player's time; while a finger drags, the thumb stays where the finger put it.
    func setPosition(seconds: Double, duration: Double, rate: Double = 0) {
        let length = duration.isFinite && duration > 0 ? duration : 0
        let enabled = length > 0
        if isEnabled != enabled { isEnabled = enabled; if !enabled { finishDrag() } }
        let value = seconds.isFinite ? max(0, seconds) : 0
        if length != self.duration { self.duration = length; setNeedsLayout() }
        if !dragging { describe(min(length, value)) }
        self.rate = rate.isFinite && rate > 0 && length > 0 ? rate : 0
        // A drag whose finger is gone (its end never came): the thumb follows the player again.
        if dragging, !isTracking { finishDrag() }
        updateLink()
        guard !dragging else { return }
        show(self.rate > 0 ? sample?() ?? value : value)
    }

    /// Formatted only when a spoken second passed, not with each of the player's reports.
    private func describe(_ seconds: Double) {
        let whole = Int(min(1e9, max(0, seconds.isFinite ? seconds : 0)))
        guard whole != described else { return }
        described = whole
        accessibilityValue = PlayerTime.spoken(seconds)
    }

    private func show(_ seconds: Double) {
        guard seconds.isFinite else { return }
        let next = duration > 0 ? min(1, max(0, seconds / duration)) : 0
        guard next != fraction else { return }
        fraction = next
        // The chapter ticks, buffer, shadow and loop don't move with the thumb.
        // Avoid laying them all out on every display refresh.
        guard bounds.width > 0 else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        positionThumb()
        CATransaction.commit()
    }

    private func positionThumb() {
        let track = self.track
        let width = track.width * CGFloat(fraction)
        fillLayer.frame = CGRect(x: track.minX, y: track.minY, width: width, height: track.height)
        thumbLayer.position = CGPoint(x: track.minX + width, y: track.midY)
    }

    /// Runs only while the media plays, the thumb shows and no finger holds it.
    private func updateLink() {
        let wanted = sample != nil && rate > 0 && !dragging && window != nil && isEnabled && !isHidden
        if wanted, link == nil {
            let link = CADisplayLink(target: TimelineGlide(owner: self), selector: #selector(TimelineGlide.tick(_:)))
            link.add(to: .main, forMode: .common)
            self.link = link
        } else if !wanted, let link {
            link.invalidate(); self.link = nil; refreshRate = 0
        }
        guard let link, duration > 0 else { return }
        // Short clips get fluid movement. For a film the thumb can take seconds
        // to move one pixel, so 60 synchronous reads per second buy nothing.
        let pixelsPerSecond = Double(track.width * traitCollection.displayScale) * rate / duration
        let preferred: Float = pixelsPerSecond < 5 ? 10 : pixelsPerSecond < 20 ? 20 : (compact || pixelsPerSecond < 45 ? 30 : 60)
        if refreshRate != preferred {
            refreshRate = preferred
            link.preferredFrameRateRange = CAFrameRateRange(minimum: min(10, preferred), maximum: preferred, preferred: preferred)
        }
    }

    func glide() { if !dragging, rate > 0, let sample { show(sample()) } }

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
        updateLink()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        place()
        CATransaction.commit()
    }

    private func place() {
        let track = self.track, height = track.height
        func x(_ time: Double) -> CGFloat { track.minX + track.width * CGFloat(duration > 0 ? min(1, max(0, time / duration)) : 0) }
        trackLayer.frame = track; trackLayer.cornerRadius = height / 2
        bufferLayer.frame = CGRect(x: track.minX, y: track.minY, width: max(0, x(marks.buffered) - track.minX), height: height)
        bufferLayer.cornerRadius = height / 2
        positionThumb()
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
        thumbLayer.bounds = CGRect(x: 0, y: 0, width: side, height: side)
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
        setDragging(true); began?(); updateLink()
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
        if rate != lastRate { Haptics.select(); lastRate = rate }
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

    /// The track and thumb grow under the finger and shrink back.
    private func setDragging(_ value: Bool) {
        dragging = value
        guard window != nil, bounds.width > 0 else { return }
        CATransaction.begin()
        CATransaction.setAnimationDuration(Design.Motion.fadeDuration); CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        place()
        CATransaction.commit()
    }

    private func finishDrag() {
        guard dragging else { return }
        setDragging(false); ended?(); setNeedsLayout()
        describe(fraction * duration)
        updateLink()
    }

    override func accessibilityIncrement() { accessibleSeek(10) }
    override func accessibilityDecrement() { accessibleSeek(-10) }
    private func accessibleSeek(_ delta: Double) {
        guard duration > 0 else { return }
        began?()
        let target = min(duration, max(0, fraction * duration + delta))
        fraction = target / duration; setNeedsLayout()
        describe(target)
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
