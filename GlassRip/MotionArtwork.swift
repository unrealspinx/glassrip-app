import AVFoundation
import SwiftUI
import UIKit

/// How each song's animated artwork is shown, as chosen in its ··· menu. The clip stays on the iPhone either way.
enum CanvasPolicy {
    /// Over the whole player, in the cover's place in its own shape, or not at all.
    enum Mode { case full, cover, hidden }

    private static let hiddenKey = "hiddenCanvases"
    private static let coverKey = "coverCanvases"

    private static func name(_ track: Track) -> String { track.key ?? track.fileName }

    private static func has(_ key: String, _ track: Track) -> Bool {
        UserDefaults.standard.stringArray(forKey: key)?.contains(name(track)) == true
    }

    private static func set(_ key: String, _ on: Bool, _ track: Track) {
        var songs = (UserDefaults.standard.stringArray(forKey: key) ?? []).filter { $0 != name(track) }
        if on { songs.append(name(track)) }
        UserDefaults.standard.set(songs, forKey: key)
    }

    static func mode(of track: Track) -> Mode {
        has(hiddenKey, track) ? .hidden : has(coverKey, track) ? .cover : .full
    }

    static func setMode(_ mode: Mode, for track: Track) {
        set(hiddenKey, mode == .hidden, track)
        set(coverKey, mode == .cover, track)
    }

    static func isHidden(_ track: Track) -> Bool { mode(of: track) == .hidden }
}

/// An iPhone with what the choice does on its screen, for the Canvas menu.
enum CanvasIcon {
    static let phone = drawn { _ in }
    /// A play mark in the middle.
    static let show = drawn { context in
        context.move(to: CGPoint(x: 5.8, y: 8.6))
        context.addLine(to: CGPoint(x: 11.8, y: 12.4))
        context.addLine(to: CGPoint(x: 5.8, y: 16.2))
        context.closePath()
        context.fillPath()
    }
    /// A diagonal cross.
    static let remove = drawn { context in
        context.move(to: CGPoint(x: 5, y: 9.4))
        context.addLine(to: CGPoint(x: 11, y: 15.4))
        context.move(to: CGPoint(x: 11, y: 9.4))
        context.addLine(to: CGPoint(x: 5, y: 15.4))
        context.strokePath()
    }
    /// A square cover on the screen.
    static let cover = drawn { context in
        context.addPath(UIBezierPath(roundedRect: CGRect(x: 4, y: 8.4, width: 8, height: 8), cornerRadius: 1.5).cgPath)
        context.fillPath()
    }

    private static func drawn(_ screen: (CGContext) -> Void) -> Image {
        let picture = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 24)).image { renderer in
            let context = renderer.cgContext
            UIColor.black.set()
            context.setLineWidth(1.7)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            context.addPath(UIBezierPath(roundedRect: CGRect(x: 1, y: 1, width: 14, height: 22), cornerRadius: 3.5).cgPath)
            context.move(to: CGPoint(x: 6.5, y: 4))
            context.addLine(to: CGPoint(x: 9.5, y: 4))
            context.strokePath()
            screen(context)
        }
        return Image(uiImage: picture.withRenderingMode(.alwaysTemplate))
    }
}

/// Animated artwork, looping without sound: across the view from `start` down, with its colours flowing on below it
/// and above it, frame by frame (`flows`), or over the whole view.
struct MotionArtworkView: UIViewRepresentable {
    let url: URL
    let isPlaying: Bool
    var flows = false
    /// Where the picture starts, and its height in widths. The middle of a taller clip is shown.
    var start: CGFloat = 0
    var shape: CGFloat = 4 / 3
    /// The height the video is filled into, in widths, when only the top `shape` of it is to show. Nil: `shape`.
    var full: CGFloat?
    /// Its colours are shown until the first frame has been read.
    var first: MeltingStill?

    final class PlayerView: UIView {
        let video = AVPlayerLayer()
        /// Holds the video and cuts off what shouldn't show of it.
        private let crop = CALayer()
        /// Shows the video a second time, upside down below itself, and fades that out at once: the picture goes on
        /// past its edge as sharp as it is. What comes after is `melt`, then `flow`.
        private let mirror = CAReplicatorLayer()
        private let mirrorFade = CAGradientLayer()
        /// The same above the picture's top edge.
        private let upper = CAReplicatorLayer()
        private let upperFade = CAGradientLayer()
        private let topMelt = CALayer()
        private let topFlow = CALayer()
        private let melt = CALayer()
        private let flow = CALayer()
        private let fade = CAGradientLayer()
        private var link: CADisplayLink?
        var looper: AVPlayerLooper?
        var url: URL?
        var flows = false
        var start: CGFloat = 0
        var shape: CGFloat = 4 / 3
        var full: CGFloat = 4 / 3

        /// The video's frame in `crop`: a little larger than its slot, so the black rows fall outside it.
        private func videoFrame(width: CGFloat, height: CGFloat) -> CGRect {
            CGRect(x: 0, y: 0, width: width, height: height).insetBy(dx: -width * ArtFlow.blackRows, dy: -height * ArtFlow.blackRows)
        }

        /// The stretch of the clip's own height that shows, as shares of it.
        private func seen(_ clip: CGSize) -> (top: CGFloat, part: CGFloat) {
            var top: CGFloat = 0, bottom: CGFloat = 1
            if clip.width > 0, clip.height > 0 {
                let filled = max(full, shape), height = max(clip.height / clip.width, filled)  // in widths
                top = (height - filled) / 2 / height
                bottom = top + shape / height
            }
            top = max(top, ArtFlow.blackRows)
            return (top, min(bottom, 1 - ArtFlow.blackRows) - top)
        }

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
            crop.masksToBounds = true
            crop.addSublayer(video)
            mirror.addSublayer(crop)
            layer.addSublayer(flow)
            layer.addSublayer(melt)
            upperFade.colors = [0, 0, 0.16, 0.5, 0.84, 1, 1].map { UIColor.black.withAlphaComponent($0).cgColor }
            upper.instanceTransform = mirror.instanceTransform  // around its middle too: the video's top edge
            upper.addSublayer(mirror)
            layer.addSublayer(topFlow)
            layer.addSublayer(topMelt)
            layer.addSublayer(upper)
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
                upper.frame = bounds
                upper.instanceCount = 1
                upper.mask = nil
                mirror.frame = upper.bounds
                mirror.instanceCount = 1
                mirror.mask = nil
                crop.frame = mirror.bounds
                video.frame = videoFrame(width: crop.bounds.width, height: crop.bounds.height)
                flow.isHidden = true
                melt.isHidden = true
                topFlow.isHidden = true
                topMelt.isHidden = true
                return
            }
            let width = bounds.width, cover = width * shape, seam = start + cover
            upper.frame = CGRect(x: 0, y: start - cover * 2, width: width, height: cover * 4)
            upper.instanceCount = start > 0 ? 2 : 1
            upperFade.frame = upper.bounds
            upper.mask = start > 0 ? upperFade : nil
            mirror.frame = CGRect(x: 0, y: cover * 2, width: width, height: cover * 2)
            mirror.instanceCount = 2
            crop.frame = CGRect(x: 0, y: 0, width: width, height: cover)
            video.frame = videoFrame(width: width, height: width * max(full, shape))
            mirrorFade.frame = mirror.bounds
            let part = Double(width * 0.05 / max(cover * 2, 1))
            mirrorFade.locations = [0, 0.5, 0.5 + part * 0.25, 0.5 + part * 0.5, 0.5 + part * 0.75, 0.5 + part].map { NSNumber(value: $0) }
            mirror.mask = mirrorFade
            let half = part / 2
            upperFade.locations = [0, 0.5 - half, 0.5 - half * 0.75, 0.5 - half * 0.5, 0.5 - half * 0.25, 0.5, 1].map { NSNumber(value: $0) }
            flow.frame = CGRect(x: 0, y: seam - 1, width: width, height: max(bounds.height - seam + 1, 1))
            fade.frame = flow.bounds
            melt.frame = CGRect(x: 0, y: seam, width: width, height: width * ArtFlow.reach)
            topFlow.frame = CGRect(x: 0, y: start - MeltingAbove.rise, width: width, height: MeltingAbove.rise + 1)
            topMelt.frame = CGRect(x: 0, y: start - width * ArtFlow.reach, width: width, height: width * ArtFlow.reach)
            flow.isHidden = false
            melt.isHidden = false
            topFlow.isHidden = start <= 0
            topMelt.isHidden = start <= 0
        }

        func show(_ stripes: CGImage?, _ edge: CGImage?, top: CGImage?, topEdge: CGImage?) {
            guard let stripes else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            flow.contents = stripes
            melt.contents = edge
            if let top {
                topFlow.contents = top
                topMelt.contents = topEdge
            }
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
                  let frame = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) else { return }
            let rows = seen(item.presentationSize)
            guard let edge = ArtFlow.edge(of: frame, rows: rows) else { return }
            let top = start > 0 ? ArtFlow.edge(of: frame, rows: rows, top: true) : nil
            show(ArtFlow.image(from: edge, rows: 16), ArtFlow.melt(frame, rows: rows),
                 top: top.flatMap { ArtFlow.above($0, rows: 16) }, topEdge: top == nil ? nil : ArtFlow.melt(frame, rows: rows, top: true))
        }
    }

    func makeUIView(context: Context) -> PlayerView { PlayerView() }

    func updateUIView(_ view: PlayerView, context: Context) {
        if view.flows != flows {
            view.flows = flows
            view.setNeedsLayout()
            view.follow(view.window != nil && flows)
        }
        if view.start != start || view.shape != shape || view.full != full ?? shape {
            view.start = start
            view.shape = shape
            view.full = full ?? shape
            view.setNeedsLayout()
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
            view.show(first?.flow, first?.melt, top: first?.top, topEdge: first?.topMelt)
        } else if !view.hasFlow {
            view.show(first?.flow, first?.melt, top: first?.top, topEdge: first?.topMelt)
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
