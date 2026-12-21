import SwiftUI
import AVFoundation
import AVKit
import VLCKit

/// A bare `AVPlayerLayer` view: lighter than `AVPlayerViewController`, and the layer Picture in
/// Picture needs. It never takes touches; gestures live on `MediaInteractionSurface`.
final class PlayerLayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    override init(frame: CGRect) { super.init(frame: frame); backgroundColor = .black; isUserInteractionEnabled = false }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

struct PlayerSurface: UIViewRepresentable {
    let player: AVPlayer
    /// The controller that owns `player`, to offer Picture in Picture from this layer.
    var controller: PlaybackController?
    var fill = false
    func makeUIView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = fill ? .resizeAspectFill : .resizeAspect
        controller?.attach(layer: view.playerLayer)
        return view
    }
    func updateUIView(_ view: PlayerLayerView, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player; controller?.attach(layer: view.playerLayer) }
        let gravity: AVLayerVideoGravity = fill ? .resizeAspectFill : .resizeAspect
        if view.playerLayer.videoGravity != gravity { view.playerLayer.videoGravity = gravity }
    }
    static func dismantleUIView(_ view: PlayerLayerView, coordinator: ()) {
        // A layer in Picture in Picture keeps its player until PiP ends.
        if !PictureInPictureRegistry.active(view.playerLayer) { view.playerLayer.player = nil }
    }
}

/// One of a VLC controller's two picture slots: its view stays put while the player in it changes
/// (a loop's waiting player and the one in front trade slots). The controller shows only the front
/// slot, in the same instant the players trade places.
struct VLCSlotView: UIViewRepresentable {
    @ObservedObject var playback: PlaybackController
    let slot: Int
    var fill = false
    func makeUIView(context: Context) -> VLCDrawableView {
        let view = VLCDrawableView()
        playback.attach(view: view, slot: slot)
        configure(view)
        return view
    }
    func updateUIView(_ view: VLCDrawableView, context: Context) {
        playback.attach(view: view, slot: slot)
        configure(view)
    }
    private func configure(_ view: UIView) {
        guard let player = playback.vlcSlots[slot] else { return }
        let mode: VLCMediaPlayer.VideoFitMode = fill ? .larger : .smaller
        if player.videoFitMode != mode { player.videoFitMode = mode }
    }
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

/// Layers currently shown in Picture in Picture.
@MainActor enum PictureInPictureRegistry {
    private static var layers: [ObjectIdentifier] = []
    static func set(_ layer: AVPlayerLayer, active: Bool) {
        let id = ObjectIdentifier(layer)
        layers.removeAll { $0 == id }
        if active { layers.append(id) }
    }
    static func active(_ layer: AVPlayerLayer) -> Bool { layers.contains(ObjectIdentifier(layer)) }
}

/// Picture in Picture for public videos played by Apple's decoder. Private media never
/// leaves the app's window unless the person allows it in Settings → Media.
extension PlaybackController {
    static let privatePictureInPictureKey = "privatePictureInPicture"
    /// Settings → Media: AirPlay for the private libraries' media (off: no AirPlay button and no
    /// video sent to another screen).
    static let privateAirPlayKey = "privateAirPlay"

    var airPlayAllowed: Bool { !privateMedia || UserDefaults.standard.bool(forKey: Self.privateAirPlayKey) }

    var pictureInPictureAllowed: Bool {
        file.entry.kind == .video && !usingVLC && AVPictureInPictureController.isPictureInPictureSupported() &&
            (!privateMedia || UserDefaults.standard.bool(forKey: Self.privatePictureInPictureKey))
    }

    func attach(layer: AVPlayerLayer) {
        guard pictureInPictureAllowed, !stopped, layer.player === player else { return }
        guard pictureInPictureLayer !== layer || pictureInPicture == nil else { return }
        if pictureInPictureActive { return }
        pictureInPicture?.delegate = nil; pictureInPictureRelay?.stop()
        let controller = AVPictureInPictureController(playerLayer: layer)
        let relay = PictureInPictureRelay(owner: self)
        controller?.delegate = relay
        pictureInPicture = controller; pictureInPictureRelay = relay; pictureInPictureLayer = layer
        relay.observe(controller)
        updatePictureInPictureAutomatic(primary: MediaSession.shared.primary === self)
    }

    func togglePictureInPicture() {
        guard let pictureInPicture else { return }
        if pictureInPicture.isPictureInPictureActive { pictureInPicture.stopPictureInPicture() } else { pictureInPicture.startPictureInPicture() }
    }

    func stopPictureInPicture() {
        if let layer = pictureInPictureLayer { PictureInPictureRegistry.set(layer, active: false) }
        if pictureInPicture?.isPictureInPictureActive == true { pictureInPicture?.stopPictureInPicture() }
        pictureInPicture?.delegate = nil; pictureInPictureRelay?.stop()
        pictureInPicture = nil; pictureInPictureRelay = nil; pictureInPictureLayer = nil
        pictureInPicturePossible = false; pictureInPictureActive = false
    }

    /// Only the player on the Lock Screen goes into Picture in Picture when the app leaves.
    /// Called on every play, pause and seek of any player: only a real change reaches the system.
    func updatePictureInPictureAutomatic(primary: Bool) {
        guard let pictureInPicture else { return }
        let automatic = primary && playing && pictureInPictureAllowed
        if pictureInPicture.canStartPictureInPictureAutomaticallyFromInline != automatic { pictureInPicture.canStartPictureInPictureAutomaticallyFromInline = automatic }
    }

    fileprivate func pictureInPicture(active: Bool) {
        pictureInPictureActive = active
        if let layer = pictureInPictureLayer { PictureInPictureRegistry.set(layer, active: active) }
        // In PiP the system draws embedded subtitles; in the app our overlay does.
        legible?.suppressesPlayerRendering = !active
    }
}

final class PictureInPictureRelay: NSObject, AVPictureInPictureControllerDelegate, @unchecked Sendable {
    weak var owner: PlaybackController?
    private var observation: NSKeyValueObservation?
    init(owner: PlaybackController) { self.owner = owner }
    func observe(_ controller: AVPictureInPictureController?) {
        observation = controller?.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] controller, _ in
            // Initial KVO fires inside makeUIView. Publish only after SwiftUI's
            // update and ignore events from a layer that has since been replaced.
            DispatchQueue.main.async { [weak self, weak controller] in
                guard let self, let owner = self.owner, !owner.stopped, let controller,
                      owner.pictureInPicture === controller, owner.pictureInPictureRelay === self else { return }
                let possible = controller.isPictureInPicturePossible
                if owner.pictureInPicturePossible != possible { owner.pictureInPicturePossible = possible }
            }
        }
    }
    func stop() { observation?.invalidate(); observation = nil; owner = nil }
    @MainActor private func currentOwner(_ controller: AVPictureInPictureController?) -> PlaybackController? {
        guard let controller, let owner, !owner.stopped,
              owner.pictureInPicture === controller, owner.pictureInPictureRelay === self else { return nil }
        return owner
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        onMain { [weak self, weak controller] in self?.currentOwner(controller)?.pictureInPicture(active: true) }
    }
    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        onMain { [weak self, weak controller] in self?.currentOwner(controller)?.pictureInPicture(active: false) }
    }
    func pictureInPictureController(_ controller: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        onMain { [weak self, weak controller] in self?.currentOwner(controller)?.pictureInPicture(active: false) }
    }

    // AVKit's completion is consumed once on the main actor; it is not a
    // Sendable closure in every SDK. No mutable result crosses threads.
    private final class RestoreReply: @unchecked Sendable {
        let finish: (Bool) -> Void
        init(_ finish: @escaping (Bool) -> Void) { self.finish = finish }
    }
    func pictureInPictureController(_ controller: AVPictureInPictureController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        let reply = RestoreReply(completionHandler)
        onMain { [weak self, weak controller] in
            let restored = self?.currentOwner(controller)?.restorePictureInterface?() ?? false
            reply.finish(restored)
        }
    }
}
