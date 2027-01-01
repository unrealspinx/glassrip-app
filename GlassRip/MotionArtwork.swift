import AVFoundation
import SwiftUI
import UIKit

/// Songs whose animated artwork was turned off in the ··· menu. The clip stays on the iPhone, so it can come back.
enum CanvasPolicy {
    private static let songsKey = "hiddenCanvases"

    private static func name(_ track: Track) -> String { track.key ?? track.fileName }

    static func isHidden(_ track: Track) -> Bool {
        UserDefaults.standard.stringArray(forKey: songsKey)?.contains(name(track)) == true
    }

    static func setHidden(_ hidden: Bool, for track: Track) {
        var songs = (UserDefaults.standard.stringArray(forKey: songsKey) ?? []).filter { $0 != name(track) }
        if hidden { songs.append(name(track)) }
        UserDefaults.standard.set(songs, forKey: songsKey)
    }
}

/// Animated artwork, looping without sound: 3:4 across the top with its bottom colours flowing on below it,
/// frame by frame (`flows`), or over the whole view.
struct MotionArtworkView: UIViewRepresentable {
    let url: URL
    let isPlaying: Bool
    var flows = false
    /// Shown until the first frame has been read.
    var firstFlow: CGImage?
    var firstMelt: CGImage?

    final class PlayerView: UIView {
        let video = AVPlayerLayer()
        /// Shows the video a second time, upside down below itself, and fades that out at once: the picture goes on
        /// past its edge as sharp as it is. What comes after is `melt`, then `flow`.
        private let mirror = CAReplicatorLayer()
        private let mirrorFade = CAGradientLayer()
        private let melt = CALayer()
        private let flow = CALayer()
        private let fade = CAGradientLayer()
        private var link: CADisplayLink?
        var looper: AVPlayerLooper?
        var url: URL?
        var flows = false

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            clipsToBounds = true
            video.videoGravity = .resizeAspectFill
            fade.colors = [1, 1, 0].map { UIColor.black.withAlphaComponent($0).cgColor }
            fade.locations = [0, 0.6, 1]  // its end fades into the still colours the page goes on with
            flow.mask = fade
            mirrorFade.colors = [1, 1, 0.84, 0.5, 0.16, 0].map { UIColor.black.withAlphaComponent($0).cgColor }
            mirror.instanceTransform = CATransform3DMakeScale(1, -1, 1)  // around its middle, which is the video's edge
            mirror.addSublayer(video)
            layer.addSublayer(flow)
            layer.addSublayer(melt)
            layer.addSublayer(mirror)
        }

        required init?(coder: NSCoder) { nil }

        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            place()
            CATransaction.commit()
        }

        func place() {
            guard flows else {
                mirror.frame = bounds
                mirror.instanceCount = 1
                mirror.mask = nil
                video.frame = mirror.bounds
                flow.isHidden = true
                melt.isHidden = true
                return
            }
            let width = bounds.width, cover = width * 4 / 3
            mirror.frame = CGRect(x: 0, y: 0, width: width, height: cover * 2)
            mirror.instanceCount = 2
            video.frame = CGRect(x: 0, y: 0, width: width, height: cover)
            mirrorFade.frame = mirror.bounds
            let part = Double(width * 0.05 / max(cover * 2, 1))
            mirrorFade.locations = [0, 0.5, 0.5 + part * 0.25, 0.5 + part * 0.5, 0.5 + part * 0.75, 0.5 + part].map { NSNumber(value: $0) }
            mirror.mask = mirrorFade
            flow.frame = CGRect(x: 0, y: cover - 1, width: width, height: max(bounds.height - cover + 1, 1))
            fade.frame = flow.bounds
            melt.frame = CGRect(x: 0, y: cover, width: width, height: width * ArtFlow.reach)
            flow.isHidden = false
            melt.isHidden = false
        }

        func show(_ stripes: CGImage?, _ edge: CGImage?) {
            guard let stripes else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            flow.contents = stripes
            melt.contents = edge
            CATransaction.commit()
        }

        var hasFlow: Bool { flow.contents != nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            follow(window != nil && flows)
        }

        /// The link keeps this view alive, so it only runs while the view is on screen.
        func follow(_ on: Bool) {
            guard on else {
                link?.invalidate()
                return link = nil
            }
            guard link == nil else { return }
            let new = CADisplayLink(target: self, selector: #selector(readFrame))
            new.preferredFrameRateRange = CAFrameRateRange(minimum: 10, maximum: 15, preferred: 15)
            new.add(to: .main, forMode: .common)
            link = new
        }

        @objc private func readFrame() {
            guard let item = video.player?.currentItem else { return }
            guard let output = item.outputs.lazy.compactMap({ $0 as? AVPlayerItemVideoOutput }).first else {
                // Small frames are enough. The looper plays several copies of the clip, each needing its own output.
                item.add(AVPlayerItemVideoOutput(pixelBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey as String: 240,
                    kCVPixelBufferHeightKey as String: 320,
                ]))
                return
            }
            let time = output.itemTime(forHostTime: CACurrentMediaTime())
            guard output.hasNewPixelBuffer(forItemTime: time),
                  let frame = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil),
                  let edge = ArtFlow.edge(of: frame) else { return }
            show(ArtFlow.image(from: edge, rows: 16), ArtFlow.melt(frame))
        }
    }

    func makeUIView(context: Context) -> PlayerView { PlayerView() }

    func updateUIView(_ view: PlayerView, context: Context) {
        if view.flows != flows {
            view.flows = flows
            view.setNeedsLayout()
            view.follow(view.window != nil && flows)
        }
        if view.url != url {
            Diagnostics.log("canvas: opened")
            let player = AVQueuePlayer()
            player.isMuted = true  // the song plays through the app's own player
            player.preventsDisplaySleepDuringVideoPlayback = false
            player.allowsExternalPlayback = false
            view.looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
            view.video.player = player
            view.url = url
            view.show(firstFlow, firstMelt)
        } else if !view.hasFlow {
            view.show(firstFlow, firstMelt)
        }
        // It holds still while the song is paused.
        if isPlaying { view.video.player?.play() } else { view.video.player?.pause() }
    }

    static func dismantleUIView(_ view: PlayerView, coordinator: ()) {
        Diagnostics.log("canvas: closed")
        view.follow(false)
        view.video.player?.pause()
        view.looper?.disableLooping()
        view.looper = nil
        view.video.player = nil
    }
}
