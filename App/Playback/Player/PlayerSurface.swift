import SwiftUI
import AVFoundation
import VLCKit

/// An `AVPlayer`'s picture, without controls; gestures live on `MediaInteractionSurface`.
struct PlayerSurface: UIViewRepresentable {
    let player: AVPlayer
    /// The controller that owns `player`: its loops and Picture in Picture use this view.
    var controller: PlaybackController?
    var fill = false
    func makeUIView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        update(view)
        return view
    }
    func updateUIView(_ view: PlayerLayerView, context: Context) { update(view) }
    private func update(_ view: PlayerLayerView) {
        view.gravity = fill ? .resizeAspectFill : .resizeAspect
        view.ready = { [weak controller] in controller?.firstPicture() }
        view.show(player)
        controller?.attach(surface: view)
    }
    static func dismantleUIView(_ view: PlayerLayerView, coordinator: ()) {
        // A layer in Picture in Picture keeps its player until PiP ends.
        if !PictureInPictureRegistry.active(view.playerLayer) { view.clear() }
    }
}

/// The picture of a controller's VLC players. The view stays put while the players in it change
/// (a loop's waiting player takes over in the instant of the turn).
struct VLCSurface: UIViewRepresentable {
    @ObservedObject var playback: PlaybackController
    var fill = false
    func makeUIView(context: Context) -> VLCDrawableView {
        let view = VLCDrawableView()
        playback.attach(host: view, fill: fill)
        return view
    }
    func updateUIView(_ view: VLCDrawableView, context: Context) { playback.attach(host: view, fill: fill) }
}

/// The picture of an item, whichever decoder plays it; black with a spinner until there is one.
struct PlaybackSurface: View {
    @ObservedObject var playback: PlaybackController
    var fill = false
    var body: some View {
        ZStack {
            Color.black
            if playback.vlc != nil { VLCSurface(playback: playback, fill: fill).transaction { $0.animation = nil } }
            else if let player = playback.player { PlayerSurface(player: player, controller: playback, fill: fill) }
            else if playback.error == nil { ProgressRing(size: 34).environment(\.colorScheme, .dark) }
        }
    }
}
