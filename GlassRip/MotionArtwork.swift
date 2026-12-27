import AVFoundation
import SwiftUI
import UIKit

/// The track's animated artwork, looping without sound across the top of the player, like Apple Music's.
struct MotionArtworkView: UIViewRepresentable {
    let url: URL
    let isPlaying: Bool

    final class PlayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
        var looper: AVPlayerLooper?
        var url: URL?
    }

    func makeUIView(context: Context) -> PlayerView {
        let view = PlayerView()
        view.isUserInteractionEnabled = false
        view.playerLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ view: PlayerView, context: Context) {
        if view.url != url {
            let player = AVQueuePlayer()
            player.isMuted = true  // the song plays through the app's own player
            player.preventsDisplaySleepDuringVideoPlayback = false
            player.allowsExternalPlayback = false
            view.looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
            view.playerLayer.player = player
            view.url = url
        }
        // It holds still while the song is paused.
        if isPlaying { view.playerLayer.player?.play() } else { view.playerLayer.player?.pause() }
    }

    static func dismantleUIView(_ view: PlayerView, coordinator: ()) {
        view.playerLayer.player?.pause()
        view.looper?.disableLooping()
        view.looper = nil
        view.playerLayer.player = nil
    }
}
