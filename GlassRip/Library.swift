import AVFoundation

/// Track metadata saved beside each audio file as `<audio file name>.json`.
struct TrackInfo: Codable, Hashable {
    var title: String?
    var artists: [String]?
    var album: String?
    var albumArtist: String?
    var releaseDate: String?
    var trackNumber: Int?
    var trackCount: Int?
    var discNumber: Int?
    var discCount: Int?
    var genres: [String]?
    var isrc: String?
    var explicit: Bool?
    var duration: Double?
    var language: String?
    var provider: String?
    var sourceURL: String?
    var audioSourceURL: String?
    var plainLyrics: String?
    var lyricsSource: String?
    var syncedLyricsSource: String?
    /// Sources whose synced lyrics were rejected for this song (three taps on the source under the lyrics).
    var skippedLyrics: [String]?
    /// The synced lyrics have a time for every word. Nil if the computer hasn't looked for word times yet.
    var wordSync: Bool?
    /// The lyrics' meaning as people wrote it, by language ("en-US"): an LRC with each line's own time.
    var translations: [String: String]?
    var instrumental: Bool?
    var trackKey: String?
    var dateAdded: Date?
    /// When the computer last looked up this track's details (Update Details).
    var detailsChecked: Date?
    /// The saved file's codec, sample rate and bit depth as the computer measured them. Nil for songs saved before 1.6.0 (the player then reads it from the audio).
    var audioQuality: AudioQuality?
}

extension TrackInfo {
    /// This song's details with another source's lyrics.
    func with(_ lyrics: PreparedTrack.Lyrics, skipped: [String]) -> TrackInfo {
        var info = self
        info.syncedLyricsSource = lyrics.syncedSource
        info.wordSync = lyrics.wordSync
        info.translations = lyrics.translations
        if let plain = lyrics.plain, !plain.isEmpty { (info.plainLyrics, info.lyricsSource) = (plain, lyrics.source) }
        info.skippedLyrics = skipped
        return info
    }

    /// Tolerant decoding: a field with an unexpected type is dropped instead of failing the whole record.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = try? c.decodeIfPresent(String.self, forKey: .title)
        artists = try? c.decodeIfPresent([String].self, forKey: .artists)
        album = try? c.decodeIfPresent(String.self, forKey: .album)
        albumArtist = try? c.decodeIfPresent(String.self, forKey: .albumArtist)
        releaseDate = try? c.decodeIfPresent(String.self, forKey: .releaseDate)
        trackNumber = try? c.decodeIfPresent(Int.self, forKey: .trackNumber)
        trackCount = try? c.decodeIfPresent(Int.self, forKey: .trackCount)
        discNumber = try? c.decodeIfPresent(Int.self, forKey: .discNumber)
        discCount = try? c.decodeIfPresent(Int.self, forKey: .discCount)
        genres = try? c.decodeIfPresent([String].self, forKey: .genres)
        isrc = try? c.decodeIfPresent(String.self, forKey: .isrc)
        explicit = try? c.decodeIfPresent(Bool.self, forKey: .explicit)
        duration = try? c.decodeIfPresent(Double.self, forKey: .duration)
        language = try? c.decodeIfPresent(String.self, forKey: .language)
        provider = try? c.decodeIfPresent(String.self, forKey: .provider)
        sourceURL = try? c.decodeIfPresent(String.self, forKey: .sourceURL)
        audioSourceURL = try? c.decodeIfPresent(String.self, forKey: .audioSourceURL)
        plainLyrics = try? c.decodeIfPresent(String.self, forKey: .plainLyrics)
        lyricsSource = try? c.decodeIfPresent(String.self, forKey: .lyricsSource)
        syncedLyricsSource = try? c.decodeIfPresent(String.self, forKey: .syncedLyricsSource)
        skippedLyrics = try? c.decodeIfPresent([String].self, forKey: .skippedLyrics)
        wordSync = try? c.decodeIfPresent(Bool.self, forKey: .wordSync)
        translations = try? c.decodeIfPresent([String: String].self, forKey: .translations)
        instrumental = try? c.decodeIfPresent(Bool.self, forKey: .instrumental)
        trackKey = try? c.decodeIfPresent(String.self, forKey: .trackKey)
        dateAdded = try? c.decodeIfPresent(Date.self, forKey: .dateAdded)
        detailsChecked = try? c.decodeIfPresent(Date.self, forKey: .detailsChecked)
        audioQuality = try? c.decodeIfPresent(AudioQuality.self, forKey: .audioQuality)
    }
}

/// A saved file plus whatever sidecars exist for it. Files without sidecars (older downloads,
/// or audio copied in through the Files app) still appear, named from the file.
///
/// While a track is still streaming, `isSaved` is false: `audioURL` is the name it will be saved
/// under, and its artwork and lyrics live in the incomplete-downloads folder until then.
struct Track: Identifiable, Hashable {
    let audioURL: URL
    var info: TrackInfo
    var artworkURL: URL?
    var lrcURL: URL?
    var motionURL: URL?
    var isSaved = true
    /// Streaming, and its lyrics (and perhaps its names and cover) are still on their way from the computer.
    var detailsPending = false
    /// Stable key (see TrackID); for older downloads it comes from the saved source link.
    var key: String?

    var id: String { audioURL.lastPathComponent }
    var fileName: String { audioURL.lastPathComponent }

    var title: String {
        if let title = info.title?.trimmingCharacters(in: .whitespaces), !title.isEmpty { return title }
        return Self.nameParts(fileName).title
    }

    var artist: String? {
        if let artists = info.artists, !artists.isEmpty { return artists.joined(separator: ", ") }
        return Self.nameParts(fileName).artist
    }

    var album: String? { info.album }

    /// Only lyrics that follow the song: ones without times are never shown.
    var hasLyrics: Bool { lrcURL != nil }

    /// Also true while the computer is still looking, so the lyrics stay open from one song to the next.
    var mayHaveLyrics: Bool { hasLyrics || detailsPending }

    /// Artwork, lyrics (or known to be instrumental) and animated artwork are all saved.
    var hasAllDetails: Bool { artworkURL != nil && (hasLyrics || info.instrumental == true) && motionURL != nil }

    /// Worth asking the computer again: something is missing and it hasn't looked in the last week.
    /// Lyrics and animated artwork that don't exist yet rarely appear within days. Songs saved before
    /// word-by-word lyrics are always asked for once more; lyrics timed only by line count as missing.
    var needsDetails: Bool {
        guard isSaved else { return false }
        if lrcURL != nil, info.wordSync == nil { return true }
        guard !hasAllDetails || (lrcURL != nil && info.wordSync != true) else { return false }
        guard let checked = info.detailsChecked else { return true }
        return Date.now.timeIntervalSince(checked) > 7 * 24 * 3600
    }

    /// "Artist - Title.m4a" → ("Artist", "Title"); anything else → (nil, file name without extension).
    static func nameParts(_ fileName: String) -> (artist: String?, title: String) {
        let stem = (fileName as NSString).deletingPathExtension
        if let range = stem.range(of: " - ") {
            let artist = stem[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
            let title = stem[range.upperBound...].trimmingCharacters(in: .whitespaces)
            if !artist.isEmpty && !title.isEmpty { return (artist, title) }
        }
        return (nil, stem)
    }
}

/// The library is just the Documents folder (visible in the Files app):
///
///     Song.m4a        audio
///     Song.m4a.json   TrackInfo (metadata, plain lyrics, track key, date added)
///     Song.m4a.lrc    synced lyrics, when available
///     Song.m4a.jpg    artwork (.png if the server sent PNG)
///
/// Sidecars are named after the full audio file name, so deleting a track removes exactly
/// these names and nothing else. File names are relative to Documents, so the library survives
/// iOS moving the app's container.
///
/// Tracks still streaming live in Caches/Incomplete/<hex of key>/ (audio.part, artwork, lyrics.lrc)
/// and move into Documents only once complete. That folder is emptied at every launch.
enum Library {
    static let audioExtensions: Set<String> = ["m4a", "mp3", "aac", "mp4", "flac", "wav", "opus", "ogg"]
    static var folder: URL { URL.documentsDirectory }

    /// Audio in Documents. Animated artwork (`<audio>.motion.mp4`) is a sidecar, not a track.
    static func isAudio(_ url: URL) -> Bool {
        audioExtensions.contains(url.pathExtension.lowercased()) && !url.lastPathComponent.hasSuffix(".motion.mp4")
    }

    static func infoURL(for audio: URL) -> URL { audio.appendingPathExtension("json") }
    static func lrcURL(for audio: URL) -> URL { audio.appendingPathExtension("lrc") }
    static func motionURL(for audio: URL) -> URL { audio.appendingPathExtension("motion.mp4") }
    static func artworkURLs(for audio: URL) -> [URL] { ["jpg", "png"].map { audio.appendingPathExtension($0) } }

    static func load() -> [Track] {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: keys, options: .skipsHiddenFiles)) ?? []
        return urls
            .filter(isAudio)
            .map(track(for:))
            .sorted { modified($0.audioURL) > modified($1.audioURL) }
    }

    static func track(for audio: URL) -> Track {
        let info = (try? Data(contentsOf: infoURL(for: audio)))
            .flatMap { try? decoder.decode(TrackInfo.self, from: $0) } ?? TrackInfo()
        let artwork = artworkURLs(for: audio).first(where: exists)
        let lrc = lyricsFit(lrcURL(for: audio), duration: info.duration) ? lrcURL(for: audio) : nil
        let motion = exists(motionURL(for: audio)) ? motionURL(for: audio) : nil
        return Track(audioURL: audio, info: info, artworkURL: artwork, lrcURL: lrc, motionURL: motion,
                     key: info.trackKey ?? TrackID.key(for: info.sourceURL))
    }

    /// Whether there are lyrics and they end with the song. Only the file's end is read.
    private static func lyricsFit(_ url: URL, duration: Double?) -> Bool {
        guard let file = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? file.close() }
        guard let size = try? file.seekToEnd() else { return true }
        try? file.seek(toOffset: size > 3000 ? size - 3000 : 0)
        let end = (try? file.readToEnd()) ?? Data()
        return LRCParser.fits(String(decoding: end, as: UTF8.self), duration: duration)
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    static func delete(_ track: Track) {
        let audio = track.audioURL
        for url in [audio, infoURL(for: audio), lrcURL(for: audio), motionURL(for: audio)] + artworkURLs(for: audio) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Writes the sidecars first and moves the complete audio in last, so a failed save never
    /// leaves a half track. Never replaces an existing file: a taken name gets a number.
    @discardableResult
    static func save(audioAt temp: URL, as name: String, info: TrackInfo,
                     syncedLyrics: String?, artwork: (data: Data, ext: String)?) throws -> URL {
        let destination = uniqueAudioURL(for: name)
        var written: [URL] = []
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let metadataURL = infoURL(for: destination)
            try encoder.encode(info).write(to: metadataURL, options: .atomic)
            written.append(metadataURL)
            if let lrc = syncedLyrics, !lrc.isEmpty {
                let url = lrcURL(for: destination)
                try Data(lrc.utf8).write(to: url, options: .atomic)
                written.append(url)
            }
            if let artwork {
                let url = destination.appendingPathExtension(artwork.ext == "png" ? "png" : "jpg")
                try artwork.data.write(to: url, options: .atomic)
                written.append(url)
            }
            try FileManager.default.moveItem(at: temp, to: destination)
            return destination
        } catch {
            written.forEach { try? FileManager.default.removeItem(at: $0) }
            throw error
        }
    }

    /// Puts another copy of a song in the place of its file. Its name, cover, lyrics, date and favorite mark stay.
    /// A copy in another kind of file (FLAC instead of M4A) gets that kind's name. Returns where the song is now.
    static func replace(_ track: Track, with temp: URL, named name: String, quality: AudioQuality?) throws -> URL {
        let audio = track.audioURL, ext = (name as NSString).pathExtension.lowercased()
        guard exists(audio) else { throw CocoaError(.fileNoSuchFile) }
        let added = modified(audio)
        var info = Self.track(for: audio).info
        SeenQualities.remember(info.audioQuality, for: track.key)  // its album keeps that badge
        SeenQualities.remember(quality, for: track.key)
        info.audioQuality = quality
        var place = audio
        if ext == audio.pathExtension.lowercased() || !audioExtensions.contains(ext) {
            _ = try FileManager.default.replaceItemAt(audio, withItemAt: temp)
        } else {
            place = uniqueAudioURL(for: (audio.lastPathComponent as NSString).deletingPathExtension + "." + ext)
            try FileManager.default.moveItem(at: temp, to: place)
            for (old, new) in zip([lrcURL(for: audio), motionURL(for: audio)] + artworkURLs(for: audio),
                                  [lrcURL(for: place), motionURL(for: place)] + artworkURLs(for: place)) where exists(old) {
                try? FileManager.default.moveItem(at: old, to: new)
            }
            let favorites = UserDefaults.standard.string(forKey: Favorites.key) ?? ""
            if Favorites.contains(track, in: favorites) {
                UserDefaults.standard.set(Favorites.toggled(Self.track(for: place), in: Favorites.toggled(track, in: favorites)), forKey: Favorites.key)
            }
            try? FileManager.default.removeItem(at: audio)
            try? FileManager.default.removeItem(at: infoURL(for: audio))
        }
        try write(info, for: place)
        try? FileManager.default.setAttributes([.modificationDate: added], ofItemAtPath: place.path(percentEncoded: false))  // not new in Recently Added
        return place
    }

    /// The audio's length read from the file, for older tracks saved without one.
    static func duration(of audio: URL) async -> Double? {
        guard let time = try? await AVURLAsset(url: audio).load(.duration), time.isNumeric, time.seconds > 0 else { return nil }
        return time.seconds
    }

    /// Saves animated artwork, unless the track was deleted in the meantime.
    static func saveMotion(_ clip: Data, for audio: URL) throws {
        guard exists(audio) else { return }
        try clip.write(to: motionURL(for: audio), options: .atomic)
    }

    /// Replaces a track's saved details without touching its audio. Lyrics from sources the server
    /// no longer uses are dropped; anything the server didn't find keeps its saved value.
    static func update(_ track: Track, with new: TrackInfo, syncedLyrics: String?,
                       artwork: (data: Data, ext: String)?) throws {
        let audio = track.audioURL, old = track.info
        guard exists(audio) else { return }
        var info = merged(old, with: new)
        // A source was down: keep what is saved, unless it was for another version of the song.
        let losesWords = old.wordSync == true && new.wordSync != true && track.lrcURL != nil
        if let lrc = syncedLyrics, !lrc.isEmpty, !losesWords {
            try Data(lrc.utf8).write(to: lrcURL(for: audio), options: .atomic)
        } else {
            info.syncedLyricsSource = old.syncedLyricsSource
            info.translations = old.translations ?? new.translations
            info.wordSync = old.wordSync ?? new.wordSync
        }
        if let artwork {
            let url = audio.appendingPathExtension(artwork.ext == "png" ? "png" : "jpg")
            try artwork.data.write(to: url, options: .atomic)
            for other in artworkURLs(for: audio) where other != url { try? FileManager.default.removeItem(at: other) }
        }
        try write(info, for: audio)
    }

    /// New details from Update Details over the old ones: what the computer didn't find is kept, and what
    /// describes this copy (its source, quality, date added) never changes. Synced lyrics are the caller's.
    static func merged(_ old: TrackInfo, with new: TrackInfo) -> TrackInfo {
        var info = new
        info.album = new.album ?? old.album
        info.albumArtist = new.albumArtist ?? old.albumArtist
        info.releaseDate = new.releaseDate ?? old.releaseDate
        info.trackNumber = new.trackNumber ?? old.trackNumber
        info.trackCount = new.trackCount ?? old.trackCount
        info.discNumber = new.discNumber ?? old.discNumber
        info.discCount = new.discCount ?? old.discCount
        info.genres = new.genres ?? old.genres
        info.isrc = new.isrc ?? old.isrc
        info.explicit = new.explicit ?? old.explicit
        info.duration = old.duration ?? new.duration
        info.language = new.language ?? old.language
        info.provider = old.provider
        info.sourceURL = old.sourceURL
        info.audioSourceURL = old.audioSourceURL
        info.audioQuality = old.audioQuality  // describes the file on this iPhone, which Update Details doesn't change
        info.trackKey = old.trackKey
        info.skippedLyrics = old.skippedLyrics
        info.dateAdded = old.dateAdded
        info.detailsChecked = old.detailsChecked  // set by markDetailsChecked once animated artwork is settled
        if (new.plainLyrics ?? "").isEmpty, old.lyricsSource != "SpotDL" {
            info.plainLyrics = old.plainLyrics
            info.lyricsSource = old.lyricsSource
        }
        return info
    }

    /// Puts another source's lyrics in place of a saved song's, whatever the old ones had: it was asked for.
    static func switchLyrics(_ audio: URL, to lyrics: PreparedTrack.Lyrics, skipped: [String]) throws {
        guard exists(audio), let synced = lyrics.synced else { return }
        try Data(synced.utf8).write(to: lrcURL(for: audio), options: .atomic)
        try write(track(for: audio).info.with(lyrics, skipped: skipped), for: audio)
    }

    /// Records that the computer has looked up everything it can for this song (see `Track.needsDetails`).
    static func markDetailsChecked(_ audio: URL) throws {
        guard exists(audio) else { return }
        var info = track(for: audio).info
        info.detailsChecked = .now
        try write(info, for: audio)
    }

    private static func write(_ info: TrackInfo, for audio: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601  // as save() writes it, or the date would no longer load
        try encoder.encode(info).write(to: infoURL(for: audio), options: .atomic)
    }

    /// A safe, unused file name in the library for a name suggested by the server.
    /// `reserved` holds names promised to tracks that are still streaming.
    static func uniqueAudioURL(for suggested: String, reserved: Set<String> = []) -> URL {
        var name = suggested
            .components(separatedBy: CharacterSet(charactersIn: "/\\:\0").union(.controlCharacters))
            .joined(separator: "-")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        var ext = (name as NSString).pathExtension.lowercased()
        if !audioExtensions.contains(ext) {
            ext = "m4a"
            name += ".m4a"
        }
        var stem = (name as NSString).deletingPathExtension
        while stem.utf8.count > 200 { stem.removeLast() }
        if stem.isEmpty { stem = "Track" }

        var candidate = folder.appending(path: "\(stem).\(ext)")
        var number = 2
        while exists(candidate) || exists(infoURL(for: candidate)) || reserved.contains(candidate.lastPathComponent) {
            candidate = folder.appending(path: "\(stem) \(number).\(ext)")
            number += 1
        }
        return candidate
    }

    // MARK: Incomplete downloads

    static var incompleteRoot: URL { URL.cachesDirectory.appending(path: "Incomplete", directoryHint: .isDirectory) }

    /// A folder for one streaming track. Hex keeps case-sensitive keys apart on any file system.
    static func incompleteName(_ key: String) -> String {
        key.utf8.map { String(format: "%02x", $0) }.joined()
    }

    static func incompleteFolder(for key: String) throws -> URL {
        let folder = incompleteRoot.appending(path: incompleteName(key), directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    static func removeIncomplete(_ key: String) {
        if let folder = try? incompleteFolder(for: key) { try? FileManager.default.removeItem(at: folder) }
    }

    /// Makes room for another copy of the song playing. Its animated artwork stays where it is, so it plays on.
    /// Returns that clip, or nil if the song has none here.
    static func clearCopy(_ key: String, keeping motion: URL?) -> URL? {
        guard let motion, exists(motion), let folder = try? incompleteFolder(for: key),
              motion.deletingLastPathComponent().lastPathComponent == folder.lastPathComponent else {
            removeIncomplete(key)
            return nil
        }
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name != motion.lastPathComponent {
            try? FileManager.default.removeItem(at: folder.appending(path: name))
        }
        return motion
    }

    /// Deletes partial downloads, except the folders in `keeping` (tracks streaming right now).
    static func clearIncomplete(keeping keys: Set<String> = []) {
        let keep = Set(keys.map(incompleteName))
        let folders = (try? FileManager.default.contentsOfDirectory(at: incompleteRoot, includingPropertiesForKeys: nil)) ?? []
        for folder in folders where !keep.contains(folder.lastPathComponent) {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    // MARK: Storage

    struct Usage {
        var savedBytes: Int64 = 0
        var savedTracks = 0
        var incompleteBytes: Int64 = 0
    }

    /// `keeping`: tracks streaming or playing now. Their partial files can't be cleared, so they aren't counted.
    static func usage(keeping keys: Set<String> = []) -> Usage {
        var usage = Usage()
        let saved = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey],
                                                                  options: .skipsHiddenFiles)) ?? []
        for url in saved {
            usage.savedBytes += size(url)
            if isAudio(url) { usage.savedTracks += 1 }
        }
        let keep = Set(keys.map(incompleteName))
        let folders = (try? FileManager.default.contentsOfDirectory(at: incompleteRoot, includingPropertiesForKeys: nil)) ?? []
        for folder in folders where !keep.contains(folder.lastPathComponent) {
            if let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey]) {
                for case let url as URL in walker { usage.incompleteBytes += size(url) }
            }
        }
        return usage
    }

    private static func size(_ url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    static func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
    }

    private static func modified(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }
}
