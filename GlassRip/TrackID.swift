import Foundation

/// Stable track keys, the same ones the computer's server uses (`track_key` in server/cache.py):
/// `yt-<video ID>` for YouTube and YouTube Music, `sp-<track ID>` for Spotify, `js-<song ID>` for JioSaavn. With them the app can
/// find a saved copy of a link without asking the computer. JioSaavn's links don't contain the
/// song ID, so they and other links get their key from the server.
enum TrackID {
    static func key(for link: String?) -> String? {
        guard let link, let parts = URLComponents(string: link.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = parts.host?.lowercased() else { return nil }
        let segments = parts.path.components(separatedBy: "/").filter { !$0.isEmpty }

        if host == "youtu.be" {
            return segments.first.flatMap(youTubeKey)
        }
        if matches(host, "youtube.com") || matches(host, "youtube-nocookie.com") {
            if let video = parts.queryItems?.first(where: { $0.name == "v" })?.value {
                return youTubeKey(video)
            }
            if segments.count >= 2, ["shorts", "live", "embed"].contains(segments[0]) {
                return youTubeKey(segments[1])
            }
            return nil
        }
        if host == "open.spotify.com" {
            var rest = segments
            if rest.first?.hasPrefix("intl-") == true { rest.removeFirst() }
            if rest.count == 2, rest[0] == "track", isID(rest[1], length: 22, extra: []) { return "sp-" + rest[1] }
        }
        return nil
    }

    /// The playlist a YouTube or YouTube Music link names, alone or together with a song.
    static func playlistID(in link: String?) -> String? {
        guard let link, let parts = URLComponents(string: link.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = parts.host?.lowercased(), host == "youtu.be" || matches(host, "youtube.com") else { return nil }
        let segments = parts.path.components(separatedBy: "/").filter { !$0.isEmpty }
        var id = parts.queryItems?.first { $0.name == "list" }?.value
        if id == nil, segments.count == 2, segments[0] == "browse", segments[1].hasPrefix("VL") { id = String(segments[1].dropFirst(2)) }
        guard let id, (2...64).contains(id.count), isID(id, length: id.count, extra: ["-", "_"]) else { return nil }
        return id
    }

    /// Whether this is a link to a Spotify playlist. The computer checks it again.
    static func isSpotifyPlaylist(_ link: String?) -> Bool {
        guard let link, let parts = URLComponents(string: link.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.host?.lowercased() == "open.spotify.com" else { return false }
        var segments = parts.path.components(separatedBy: "/").filter { !$0.isEmpty }
        if segments.first?.hasPrefix("intl-") == true { segments.removeFirst() }
        return segments.count == 2 && segments[0] == "playlist" && isID(segments[1], length: 22, extra: [])
    }

    /// A key as the server makes it; anything else is refused before it reaches a URL or a file name.
    static func isValid(_ key: String) -> Bool {
        if key.hasPrefix("yt-") { return isID(String(key.dropFirst(3)), length: 11, extra: ["-", "_"]) }
        if key.hasPrefix("sp-") { return isID(String(key.dropFirst(3)), length: 22, extra: []) }
        if key.hasPrefix("js-") {
            let id = key.dropFirst(3)
            return (4...32).contains(id.count) && isID(String(id), length: id.count, extra: ["-", "_"])
        }
        if key.hasPrefix("url-") {
            let hex = key.dropFirst(4)
            return hex.count == 24 && hex.allSatisfy { $0.isHexDigit && !$0.isUppercase }
        }
        return false
    }

    /// True for text that should be played as a link instead of searched for.
    static func looksLikeLink(_ text: String) -> Bool {
        let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.contains(" ") { return false }
        return lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("www.")
            || ["youtu.be/", "youtube.com/", "spotify.com/", "jiosaavn.com/", "tidal.com/"].contains { lower.contains($0) }
    }

    /// Adds https:// to a pasted link that lacks a scheme.
    static func normalizedLink(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.contains("://") ? trimmed : "https://" + trimmed
    }

    /// The last part of a jiosaavn.com song link. It names the song, but it isn't its ID.
    static func jioSaavnToken(_ link: String?) -> String? {
        guard let link, let parts = URLComponents(string: link), let host = parts.host?.lowercased(),
              host == "jiosaavn.com" || host == "www.jiosaavn.com" else { return nil }
        let segments = parts.path.components(separatedBy: "/").filter { !$0.isEmpty }
        return segments.count == 3 && segments[0] == "song" ? segments[2] : nil
    }

    private static func youTubeKey(_ id: String) -> String? {
        isID(id, length: 11, extra: ["-", "_"]) ? "yt-" + id : nil
    }

    private static func matches(_ host: String, _ domain: String) -> Bool {
        host == domain || host.hasSuffix("." + domain)
    }

    private static func isID(_ text: String, length: Int, extra: Set<Character>) -> Bool {
        text.count == length && text.allSatisfy { ($0.isASCII && ($0.isLetter || $0.isNumber)) || extra.contains($0) }
    }
}
