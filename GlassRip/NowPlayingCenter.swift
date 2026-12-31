import AVFoundation
import MediaPlayer
import UIKit

/// Publishes the current track to the lock screen, Control Center and Dynamic Island, and answers their buttons.
@MainActor
final class NowPlayingCenter {
    private var shownTrack: Track?
    private var info: [String: Any] = [:]

    /// `player` lives as long as the app, but is held weakly because it owns this object.
    init(player: Player) {
        let commands = MPRemoteCommandCenter.shared()
        func handle(_ command: MPRemoteCommand, _ action: @escaping @MainActor (Player, Double?) -> Void) {
            command.addTarget { [weak player] event in
                let position = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime
                Task { @MainActor in
                    if let player { action(player, position) }
                }
                return .success
            }
        }
        handle(commands.playCommand) { player, _ in if !player.isPlaying { player.togglePlayPause() } }
        handle(commands.pauseCommand) { player, _ in if player.isPlaying { player.togglePlayPause() } }
        handle(commands.togglePlayPauseCommand) { player, _ in player.togglePlayPause() }
        handle(commands.nextTrackCommand) { player, _ in player.next() }
        handle(commands.previousTrackCommand) { player, _ in player.previous() }
        handle(commands.changePlaybackPositionCommand) { player, position in
            if let position { player.seek(to: position) }
        }
    }

    /// Describes the track again at the next update.
    func forget() { shownTrack = nil }

    func update(_ player: Player) {
        let center = MPNowPlayingInfoCenter.default()
        guard let track = player.current else {
            shownTrack = nil
            info = [:]
            center.nowPlayingInfo = nil
            return
        }
        if track != shownTrack {
            shownTrack = track
            info = Self.describe(track)
        }
        info[MPMediaItemPropertyPlaybackDuration] = player.duration > 0 ? player.duration : track.info.duration
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = player.currentTime
        info[MPNowPlayingInfoPropertyPlaybackRate] = player.isPlaying && !player.isBuffering ? player.speed : 0.0
        info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = player.speed
        center.nowPlayingInfo = info
        #if DEBUG
        NSLog("GlassRipNowPlaying keys=%@ supportedAnimated=%@", (center.nowPlayingInfo ?? [:]).keys.sorted().joined(separator: ","),
              MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys.joined(separator: ","))
        #endif
        MPRemoteCommandCenter.shared().nextTrackCommand.isEnabled = player.hasNext
    }

    private static func describe(_ track: Track) -> [String: Any] {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        info[MPMediaItemPropertyArtist] = track.artist
        info[MPMediaItemPropertyAlbumTitle] = track.album
        if let url = track.artworkURL, let image = UIImage(contentsOfFile: url.path(percentEncoded: false)) {
            info[MPMediaItemPropertyArtwork] = artwork(image)
        }
        let tall = MPNowPlayingInfoProperty3x4AnimatedArtwork
        if let video = track.motionURL, !CanvasPolicy.isHidden(track), MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys.contains(tall) {
            info[tall] = animatedArtwork(video, id: track.fileName)
        }
        return info
    }

    // The system calls these handlers on its own threads, so they must not belong to the main actor.

    private nonisolated static func artwork(_ image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }

    private nonisolated static func animatedArtwork(_ video: URL, id: String) -> MPMediaItemAnimatedArtwork {
        MPMediaItemAnimatedArtwork(
            artworkID: id,
            previewImageRequestHandler: { _ in await firstFrame(of: video) },
            videoAssetFileURLRequestHandler: { _ in video })
    }

    private nonisolated static func firstFrame(of video: URL) async -> UIImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: video))
        guard let frame = try? await generator.image(at: .zero).image else { return nil }
        return UIImage(cgImage: frame)
    }
}
