import Foundation

/// A song as a list from elsewhere names it, before the computer has found it.
struct ListedSong: Codable, Hashable {
    var title: String
    var artists: [String]
    var album: String?
    var duration: Double?
    var explicit: Bool?
}

/// Reads the text file TuneMyMusic exports: one song on each line, as "Artist - Title".
enum SongList {
    static func songs(in text: String) -> [ListedSong] {
        var seen = Set<ListedSong>()
        return text.components(separatedBy: .newlines).compactMap { line in
            guard let song = song(in: line), seen.insert(song).inserted else { return nil }
            return song
        }
    }

    /// The first dash divides: titles often have another one ("Ink - Live"), artists hardly ever do.
    static func song(in line: String) -> ListedSong? {
        let line = line.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\u{FEFF}")))
        let dashes = [" - ", " – ", " — "].compactMap { line.range(of: $0) }
        guard let dash = dashes.min(by: { $0.lowerBound < $1.lowerBound }) else { return nil }
        let artist = line[..<dash.lowerBound].trimmingCharacters(in: .whitespaces)
        let title = line[dash.upperBound...].trimmingCharacters(in: .whitespaces)
        guard !artist.isEmpty, !title.isEmpty else { return nil }
        return ListedSong(title: title, artists: [artist])
    }

    /// UTF-8, as TuneMyMusic writes it, or what another program may have saved it as since.
    static func text(from data: Data) -> String? {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) { return String(data: data, encoding: .utf16) }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252)
    }

    /// "My Spotify Library.txt" is "My Spotify Library", also when it was downloaded twice.
    static func name(ofFile file: String) -> String {
        let stem = (file as NSString).deletingPathExtension
            .replacingOccurrences(of: #"\s*\(\d+\)$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "_", with: " ")
            .trimmingCharacters(in: .whitespaces)
        return stem.isEmpty ? "Imported Playlist" : stem
    }
}
