import CryptoKit
import Foundation

/// A song that was listened to, for Last.fm.
struct Scrobble: Codable, Hashable {
    var artist: String
    var title: String
    var album: String?
    var duration: Int?
    /// When the song started.
    var time: Int

    /// Last.fm counts a song longer than 30 seconds once half of it, or four minutes, were listened to.
    static func counts(listened: Double, of duration: Double) -> Bool {
        duration > 30 && listened >= min(duration / 2, 240)
    }

    /// The fields of `track.scrobble` for up to 50 songs.
    static func fields(_ songs: [Scrobble]) -> [String: String] {
        var fields: [String: String] = [:]
        for (index, song) in songs.prefix(50).enumerated() {
            fields["artist[\(index)]"] = song.artist
            fields["track[\(index)]"] = song.title
            fields["timestamp[\(index)]"] = String(song.time)
            fields["album[\(index)]"] = song.album
            fields["duration[\(index)]"] = song.duration.map { String($0) }
        }
        return fields
    }
}

/// How Last.fm wants its requests: signed with the account's own shared secret.
enum LastFMRequest {
    /// Every field in order of its name (by byte), each name followed by its value, then the secret, as an MD5.
    static func signature(_ fields: [String: String], secret: String) -> String {
        let names = fields.keys.filter { $0 != "format" && $0 != "callback" }.sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }
        let text = names.map { $0 + (fields[$0] ?? "") }.joined() + secret
        return Insecure.MD5.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func body(_ fields: [String: String]) -> Data {
        let plain = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        let encoded = fields.map { name, value in
            [name, value].map { $0.addingPercentEncoding(withAllowedCharacters: plain) ?? "" }.joined(separator: "=")
        }
        return Data(encoded.joined(separator: "&").utf8)
    }

    /// Sending again later can help: Last.fm is down, busy, or had trouble of its own.
    static func isTemporary(_ code: Int) -> Bool { [8, 11, 16, 29].contains(code) }
}
