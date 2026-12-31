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
/// frame by frame, or over the whole view.
struct MotionArtworkView: UIViewRepresentable {
    let url: URL
    let isPlaying: Bool
    var flows = false
    var fills = false
    /// Shown until the first frame has been read.
    var firstFlow: CGImage?

    final class PlayerView: UIView {
        let video = AVPlayerLayer()
        private let flow = CALayer()
        private let fade = CAGradientLayer()
        private var link: CADisplayLink?
        var looper: AVPlayerLooper?
        var url: URL?
        var flows = false
        var fills = false

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            clipsToBounds = true
            video.videoGravity = .resizeAspectFill
            fade.colors = [0, 0.16, 0.5, 0.84, 1].map { UIColor.black.withAlphaComponent($0).cgColor }
            flow.mask = fade
            layer.addSublayer(video)
            layer.addSublayer(flow)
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
            guard flows, !fills else {
                video.frame = bounds
                flow.opacity = 0
                return
            }
            let cover = bounds.width * 4 / 3
            video.frame = CGRect(x: 0, y: 0, width: bounds.width, height: cover)
            let top = cover * MeltingArt.seam
            flow.frame = CGRect(x: 0, y: top, width: bounds.width, height: max(bounds.height - top, 1))
            fade.frame = flow.bounds
            let part = min(1, (cover - top) / flow.bounds.height)
            fade.locations = [0, 0.25, 0.5, 0.75, 1].map { NSNumber(value: Double(part) * $0) }
            flow.opacity = 1
        }

        func show(_ image: CGImage?) {
            guard let image else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            flow.contents = image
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
            guard !fills, let item = video.player?.currentItem else { return }
            guard let output = item.outputs.lazy.compactMap({ $0 as? AVPlayerItemVideoOutput }).first else {
                // Small frames are enough. The looper plays several copies of the clip, each needing its own output.
                item.add(AVPlayerItemVideoOutput(pixelBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey as String: 96,
                    kCVPixelBufferHeightKey as String: 128,
                ]))
                return
            }
            let time = output.itemTime(forHostTime: CACurrentMediaTime())
            guard output.hasNewPixelBuffer(forItemTime: time),
                  let frame = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil),
                  let edge = ArtFlow.edge(of: frame) else { return }
            show(ArtFlow.image(from: edge))
        }
    }

    func makeUIView(context: Context) -> PlayerView { PlayerView() }

    func updateUIView(_ view: PlayerView, context: Context) {
        if view.flows != flows {
            view.flows = flows
            view.setNeedsLayout()
            view.follow(view.window != nil && flows)
        }
        if view.fills != fills {
            view.fills = fills
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.35)
            CATransaction.setDisableActions(UIAccessibility.isReduceMotionEnabled)
            view.place()
            CATransaction.commit()
        }
        if view.url != url {
            let player = AVQueuePlayer()
            player.isMuted = true  // the song plays through the app's own player
            player.preventsDisplaySleepDuringVideoPlayback = false
            player.allowsExternalPlayback = false
            view.looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
            view.video.player = player
            view.url = url
            view.show(firstFlow)
        } else if !view.hasFlow {
            view.show(firstFlow)
        }
        // It holds still while the song is paused.
        if isPlaying { view.video.player?.play() } else { view.video.player?.pause() }
    }

    static func dismantleUIView(_ view: PlayerView, coordinator: ()) {
        view.follow(false)
        view.video.player?.pause()
        view.looper?.disableLooping()
        view.looper = nil
        view.video.player = nil
    }
}
