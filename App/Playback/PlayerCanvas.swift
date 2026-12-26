import UIKit
import AVFoundation
import VLCKit

/// Where an Apple player draws. Lighter than `AVPlayerViewController`; it never takes touches. While a
/// loop has a second player, that one has a layer of its own underneath, its picture ready: taking
/// over is only a change of order.
final class PlayerLayerView: UIView {
    private final class Canvas: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
    /// The first picture is there to be seen.
    var ready: (() -> Void)?
    private var watching: NSKeyValueObservation?
    private var front = Canvas()
    private var waiting: Canvas?
    var playerLayer: AVPlayerLayer { front.playerLayer }
    var gravity = AVLayerVideoGravity.resizeAspect {
        didSet { for canvas in [front, waiting] where canvas?.playerLayer.videoGravity != gravity { canvas?.playerLayer.videoGravity = gravity } }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black; isUserInteractionEnabled = false
        fit(front)
        watching = front.playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
            guard layer.isReadyForDisplay else { return }
            Task { @MainActor in self?.ready?(); self?.watching = nil }
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func fit(_ canvas: Canvas) {
        canvas.frame = bounds; canvas.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        canvas.playerLayer.videoGravity = gravity
        insertSubview(canvas, at: 0)
    }

    /// `player` is the one to see.
    func show(_ player: AVPlayer) {
        if playerLayer.player === player { return }
        guard let next = waiting, next.playerLayer.player === player else { playerLayer.player = player; return }
        UIView.performWithoutAnimation { bringSubviewToFront(next) }
        waiting = front; front = next
    }
    /// `player` waits under the one shown (nil: nobody does).
    func prepare(_ player: AVPlayer?) {
        guard let player else { waiting?.playerLayer.player = nil; waiting?.removeFromSuperview(); waiting = nil; return }
        if waiting == nil { let canvas = Canvas(); fit(canvas); waiting = canvas }
        if waiting?.playerLayer.player !== player { waiting?.playerLayer.player = player }
    }
    func clear() { prepare(nil); playerLayer.player = nil }
}

/// Where a VLC player draws. VLC sizes its own view to this one when the video starts but adds it
/// only later, when the first picture is ready; a size that changed in between (the player opening
/// from a picture, a rotation) left the video small in the top corner. Its views always fill this
/// one, and each change makes VLC measure again.
final class VLCDrawableView: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear; isUserInteractionEnabled = false; clipsToBounds = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func didAddSubview(_ subview: UIView) {
        super.didAddSubview(subview)
        subview.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        subview.frame = bounds
        subview.setNeedsLayout()
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        for view in subviews where view.frame != bounds { view.frame = bounds; view.setNeedsLayout() }
    }
}
