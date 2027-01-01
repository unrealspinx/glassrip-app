import Foundation

/// A song that was listened to, for ListenBrainz.
struct Listen: Codable, Hashable {
    var artist: String
    var title: String
    var album: String?
    /// In seconds.
    var duration: Int?
    /// When the song started. Nil for the one playing now.
    var time: Int?
    var artists: [String]?
    var isrc: String?

    enum Kind: String { case single, several = "import", playing = "playing_now" }

    /// ListenBrainz counts a song once half of it, or four minutes, were listened to.
    static func counts(listened: Double, of duration: Double) -> Bool {
        duration > 0 && listened >= min(duration / 2, 240)
    }

    /// The body of `submit-listens`. What a song doesn't have is left out: ListenBrainz refuses empty fields.
    static func body(_ songs: [Listen], playing: Bool = false, version: String) -> [String: Any] {
        let kind: Kind = playing ? .playing : songs.count == 1 ? .single : .several
        return ["listen_type": kind.rawValue, "payload": songs.map { song in
            var extra: [String: Any] = ["media_player": "GlassRip", "submission_client": "GlassRip", "submission_client_version": version]
            if let duration = song.duration, duration > 0 { extra["duration_ms"] = duration * 1000 }
            if let artists = song.artists, !artists.isEmpty { extra["artist_names"] = artists }
            if let isrc = song.isrc, !isrc.isEmpty { extra["isrc"] = isrc }
            var track: [String: Any] = ["artist_name": song.artist, "track_name": song.title, "additional_info": extra]
            if let album = song.album, !album.isEmpty { track["release_name"] = album }
            var listen: [String: Any] = ["track_metadata": track]
            if !playing, let time = song.time { listen["listened_at"] = time }
            return listen
        }]
    }

    /// Sending again later can help: ListenBrainz is busy or has trouble of its own.
    static func isTemporary(_ status: Int) -> Bool { status == 429 || status >= 500 }
}
