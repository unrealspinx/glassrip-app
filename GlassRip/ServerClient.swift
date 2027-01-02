import Foundation

/// A message for the user plus the underlying diagnostic.
struct Notice: Equatable {
    enum Kind { case success, warning, error }
    var kind: Kind
    var message: String
    var detail: String?
}

struct ServerError: LocalizedError {
    var message: String
    var detail: String?
    var code: String?
    var errorDescription: String? { message }
    var notice: Notice { Notice(kind: .error, message: message, detail: detail) }
}

/// A track the computer is preparing or has prepared, from POST /resolve and GET /tracks/<key>.
struct PreparedTrack: Decodable {
    struct Lyrics: Decodable {
        var plain: String?
        var synced: String?
        var source: String?
        var syncedSource: String?
        var instrumental: Bool?
        var wordSync: Bool?
        var translations: [String: String]?
    }
    struct Artwork: Decodable {
        var mimeType: String?
        var base64: String?
    }
    var key: String
    var stage: String?
    var filename: String?
    var contentType: String?
    var size: Int64?
    var etag: String?
    var track: TrackInfo?
    var lyrics: Lyrics?
    var artwork: Artwork?
    /// The quality of the copy these bytes come from (lossless copies are under the song's own key).
    var audioQuality: AudioQuality?
    /// Ready, but the lyrics (and perhaps the names and the cover) are still being looked up.
    var detailsPending: Bool?
    /// No Dolby Atmos this time, because a source for it is resting after an error or limit.
    var atmosBusy: Bool?
    var error: String?
    var detail: String?
    var code: String?

    var info: TrackInfo {
        var info = Self.info(track, lyrics)
        info.audioQuality = audioQuality
        return info
    }
    var artworkData: (data: Data, ext: String)? { Self.file(artwork) }

    /// The track record to save, with the lyrics details filled in.
    static func info(_ track: TrackInfo?, _ lyrics: Lyrics?) -> TrackInfo {
        var info = track ?? TrackInfo()
        info.plainLyrics = lyrics?.plain
        info.lyricsSource = lyrics?.source
        info.syncedLyricsSource = lyrics?.syncedSource
        info.instrumental = lyrics?.instrumental
        info.wordSync = lyrics?.wordSync
        info.translations = lyrics?.translations
        return info
    }

    static func file(_ artwork: Artwork?) -> (data: Data, ext: String)? {
        guard let base64 = artwork?.base64, let data = Data(base64Encoded: base64) else { return nil }
        return (data, artwork?.mimeType == "image/png" ? "png" : "jpg")
    }
}

/// New details for a saved track, from POST /refresh.
struct JobStatus: Decodable {
    var stage: String?
    var track: TrackInfo?
    var lyrics: PreparedTrack.Lyrics?
    var artwork: PreparedTrack.Artwork?

    var info: TrackInfo { PreparedTrack.info(track, lyrics) }
    var artworkFile: (data: Data, ext: String)? { PreparedTrack.file(artwork) }
}

/// One playable search result from GET /search.
struct SearchResult: Codable, Identifiable, Hashable {
    var key: String
    var url: String
    var title: String?
    var artists: [String]?
    var album: String?
    var duration: Double?
    var explicit: Bool?
    var source: String?
    var artwork: String?
    /// The same picture, large. Only for songs found for a playlist.
    var cover: String?
    /// YouTube Music's IDs for the album and for each artist, for their pages.
    var albumId: String?
    var artistRefs: [PageArtist]?
    /// On an album page.
    var trackNumber: Int?

    var id: String { key }
    var displayTitle: String { title ?? "Untitled" }
    var artistText: String? { artists.flatMap { $0.isEmpty ? nil : $0.joined(separator: ", ") } }
    var sourceName: String { Self.sourceName(source) }

    static func sourceName(_ source: String?) -> String {
        switch source {
        case "jiosaavn": "JioSaavn"
        case "youtube": "YouTube"
        default: "YouTube Music"
        }
    }
}

/// A playlist from elsewhere, as the computer read it.
struct ListedPlaylist: Decodable {
    var title: String
    var owner: String?
    var artwork: String?
    var total: Int?
    var share: String?
    var songs: [ListedSong]
}

/// A listed song on YouTube Music. Nil and not `retry`: YouTube Music doesn't have it.
struct SongMatch: Decodable {
    var song: SearchResult?
    var retry: Bool?
}

/// Where a text search looks.
enum SearchSource: String {
    case jiosaavn, youtube
}

/// GET /search: the results, and why they aren't from the first choice of source, if so. `more`: some clean songs
/// may still be replaced by their explicit versions, which the same search without `quick` answers with.
struct SearchAnswer: Decodable {
    var results: [SearchResult]
    var notice: String?
    var more: Bool?
}

/// GET /search/artist: the artist named exactly what was searched, with a picture (Spotify's, else Apple
/// Music's, else YouTube Music's) and the YouTube Music ID their page opens with.
struct SearchArtist: Decodable, Hashable {
    var name: String
    var id: String
    var image: String?
}

/// GET /search/artist also names the album called what was searched, the explicit edition when there is one.
struct SearchAlbum: Decodable, Hashable {
    var id: String?
    var title: String
    var artist: String?
    var year: String?
    var kind: String?
    var explicit: Bool?
    var image: String?
}

/// The artist and the album a search names, each nil when there is none.
struct SearchHits: Decodable, Hashable {
    var artist: SearchArtist?
    var album: SearchAlbum?
}

/// An HTTPS source the computer asks for audio, as GET /sources describes it. Its manifest URL stays on the computer.
struct AudioSource: Decodable, Identifiable, Equatable {
    struct Status: Decodable, Equatable {
        var state: String?
        var message: String?
    }
    var id: String
    var name: String
    var role: String?
    var address: String?
    var enabled: Bool
    var status: Status?
    /// Whether its last check found Dolby Atmos; nil before the first one.
    var atmos: Bool?

    /// The address without what comes before its main name, such as "addon.", to fit beside the buttons.
    var shortAddress: String? {
        guard var parts = address?.split(separator: "."), parts.count > 2 else { return address }
        while parts.count > 2, parts[1].count > 3 { parts.removeFirst() }  // never just an ending such as "co.uk"
        return parts.joined(separator: ".")
    }

    var statusText: String { !enabled ? "Off" : status?.message ?? "Not used yet" }
}

struct SourceList: Decodable, Equatable {
    /// "fast" or "lossless": how long a song waits for a source.
    var mode: String
    var sources: [AudioSource]
    /// The sources with Dolby Atmos in the order they are asked for it. Nil from a computer that can't check for it.
    var atmosOrder: [String]?

    var atmosSources: [AudioSource] { (atmosOrder ?? []).compactMap { id in sources.first { $0.id == id } } }
}

struct SourceManifest: Decodable {
    var name: String
    var capabilities: [String]?
}

/// Talks to server.py: over plain HTTP at home, or over HTTPS through the computer's online address.
struct ServerClient {
    let base: URL
    let token: String

    /// For requests the computer answers only once something has happened, so that they don't use up the few
    /// connections to it that searches and covers share.
    private static let waiting: URLSession = {
        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = 12
        config.urlCache = nil
        return URLSession(configuration: config)
    }()

    /// The computer's online address, where every byte takes its time.
    private var isOnline: Bool { base.scheme?.lowercased() == "https" }

    init?(address: String, token: String) {
        var text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return nil }
        if !text.contains("://") { text = "http://" + text }
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host() != nil else { return nil }
        base = url
        self.token = token.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func request(_ path: String, timeout: TimeInterval) -> URLRequest {
        var request = URLRequest(url: base.appending(path: path), timeoutInterval: timeout)
        if !token.isEmpty { request.setValue(token, forHTTPHeaderField: "X-GlassRip-Token") }
        return request
    }

    /// Whether a GlassRip server is at this address, within two seconds. Sends no token, so another
    /// device that has this address on a different network learns nothing.
    func answers() async -> Bool {
        let probe = URLRequest(url: base.appending(path: "health"), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 2)
        guard let (_, response) = try? await URLSession.shared.data(for: probe) else { return false }
        return (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Server")?.hasPrefix("GlassRip") == true
    }

    func health() async throws -> [String: Any] {
        let (data, response) = try await URLSession.shared.data(for: request("health", timeout: 10))
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw Self.serverError(status: status, data: data) }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    /// POST /restart: the server's instance before it stops. The next one answers /health with another.
    func restart() async throws -> String {
        var post = request("restart", timeout: 15)
        post.httpMethod = "POST"
        post.setValue("application/json", forHTTPHeaderField: "Content-Type")
        post.httpBody = Data(#"{"restart": true}"#.utf8)
        let answer = try JSONSerialization.jsonObject(with: try await send(post)) as? [String: Any]
        return answer?["instance"] as? String ?? ""
    }

    /// Songs from JioSaavn or YouTube through the computer. Cancelling the task cancels the request.
    /// Servers before JioSaavn support ignore `source` and search YouTube Music. `quick` doesn't wait for explicit
    /// versions of clean songs (see `SearchAnswer.more`); servers before 1.8 ignore it.
    func search(_ query: String, source: SearchSource, quick: Bool = false) async throws -> SearchAnswer {
        var get = request("search", timeout: 30)
        var items = [URLQueryItem(name: "q", value: query), URLQueryItem(name: "source", value: source.rawValue)]
        if quick { items.append(URLQueryItem(name: "quick", value: "1")) }
        get.url = get.url?.appending(queryItems: items)
        return try JSONDecoder().decode(SearchAnswer.self, from: try await send(get))
    }

    /// Songs like this one, to play after it. Older servers answer 404.
    func radio(after track: Track) async throws -> [SearchResult] {
        try await radio(track.title, track.info.artists ?? track.artist.map({ [$0] }) ?? [], track.info.duration, key: track.key)
    }

    func radio(like song: SearchResult) async throws -> [SearchResult] {
        try await radio(song.displayTitle, song.artists ?? [], song.duration, key: TrackID.isValid(song.key) ? song.key : nil)
    }

    private func radio(_ title: String, _ artists: [String], _ duration: Double?, key: String?) async throws -> [SearchResult] {
        var items = [URLQueryItem(name: "title", value: title)]
        if let key { items.append(URLQueryItem(name: "key", value: key)) }
        for artist in artists { items.append(URLQueryItem(name: "artist", value: artist)) }
        if let duration { items.append(URLQueryItem(name: "duration", value: String(duration))) }
        var get = request("radio", timeout: 30)
        get.url = get.url?.appending(queryItems: items)
        struct Answer: Decodable { var results: [SearchResult] }
        return try JSONDecoder().decode(Answer.self, from: try await send(get)).results
    }

    /// GET /import: a public Spotify playlist's name, cover and songs.
    func spotifyPlaylist(_ link: String) async throws -> ListedPlaylist {
        var get = request("import", timeout: 100)
        get.url = get.url?.appending(queryItems: [URLQueryItem(name: "link", value: link)])
        return try JSONDecoder().decode(ListedPlaylist.self, from: try await send(get))
    }

    /// POST /match: each song's place on YouTube Music, in the same order.
    func match(_ songs: [ListedSong]) async throws -> [SongMatch] {
        struct Question: Encodable { var songs: [ListedSong] }
        struct Answer: Decodable { var results: [SongMatch] }
        var post = request("match", timeout: 60)
        post.httpMethod = "POST"
        post.setValue("application/json", forHTTPHeaderField: "Content-Type")
        post.httpBody = try JSONEncoder().encode(Question(songs: songs))
        return try JSONDecoder().decode(Answer.self, from: try await send(post)).results
    }

    /// A prepared song's whole file, in a temporary place. Throws unless every byte arrived.
    func download(_ key: String, size: Int64) async throws -> URL {
        let (file, response) = try await URLSession.shared.download(for: request("stream/\(key)", timeout: 120))
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let arrived = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) }
        guard status == 200, arrived == size else {
            let answer = status == 200 ? nil : try? Data(contentsOf: file)
            try? FileManager.default.removeItem(at: file)
            if let answer { throw Self.serverError(status: status, data: answer) }
            throw ServerError(message: "The song didn't arrive completely.", detail: "\(arrived ?? 0) of \(size) bytes", code: "incomplete")
        }
        return file
    }

    /// The artist and the album called `query`. Servers before 1.5.1 answer 404; before 1.6.4 they name no album.
    func searchHits(_ query: String) async throws -> SearchHits {
        var get = request("search/artist", timeout: 20)
        get.url = get.url?.appending(queryItems: [URLQueryItem(name: "q", value: query)])
        return try JSONDecoder().decode(SearchHits.self, from: try await send(get))
    }

    /// The album's animated artwork as MP4, or nil if there is none. The computer looks for it after preparing
    /// the audio: ask at `tracks/<key>/motion` for a streamed track, or `jobs/<id>/motion` after a refresh.
    /// `definite` is true when the server answered for sure: a clip, or "this album has no animated artwork".
    /// It is false when the computer couldn't be reached, refused the token or never finished.
    /// The computer answers the moment it knows; one before 1.8 answers at once and is asked again.
    func motion(_ path: String, patience: TimeInterval = 60) async -> (clip: Data?, definite: Bool) {
        let end = Date.now + patience
        while Date.now < end, !Task.isCancelled {
            var get = request(path, timeout: 40)
            get.url = get.url?.appending(queryItems: [URLQueryItem(name: "wait", value: "20")])
            let asked = Date.now
            guard let (data, response) = try? await Self.waiting.data(for: get),
                  let status = (response as? HTTPURLResponse)?.statusCode else { return (nil, false) }
            if status == 200 { return (data, true) }
            if status == 404 {
                let reply = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                return (nil, reply?["code"] as? String == "no_motion")
            }
            guard status == 202 else { return (nil, false) }
            if Date.now.timeIntervalSince(asked) < 1 { try? await Task.sleep(for: .seconds(1.5)) }
        }
        return (nil, false)
    }

    /// POST /refresh. Current titles, artwork and lyrics for a track that is already on the iPhone.
    func refresh(_ track: Track, duration: Double?, jobID: String) async throws -> JobStatus {
        var post = request("refresh", timeout: 90)
        post.httpMethod = "POST"
        post.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = ["job": jobID, "title": track.title]
        body["artists"] = track.info.artists ?? track.artist.map { [$0] }
        body["album"] = track.album
        body["duration"] = duration
        body["key"] = track.key  // JioSaavn songs keep JioSaavn's own details
        body["skipLyrics"] = track.info.skippedLyrics
        post.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: post)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw Self.serverError(status: status, data: data) }
        return try JSONDecoder().decode(JobStatus.self, from: data)
    }

    /// POST /lyrics. The song's lyrics again, without the sources in `skipped`.
    func lyrics(for track: Track, duration: Double?, skipping skipped: [String]) async throws -> PreparedTrack.Lyrics {
        var post = request("lyrics", timeout: 60)
        post.httpMethod = "POST"
        post.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = ["title": track.title, "skipLyrics": skipped]
        body["artists"] = track.info.artists ?? track.artist.map { [$0] }
        body["album"] = track.album
        body["duration"] = duration
        body["isrc"] = track.info.isrc  // lrc.red tells recordings apart by these two
        body["explicit"] = track.info.explicit
        post.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: post)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw Self.serverError(status: status, data: data) }
        return try JSONDecoder().decode(PreparedTrack.Lyrics.self, from: data)
    }

    /// Asks the computer to prepare a link. Returns at once with its stage; ready when already cached.
    /// `prefetch` marks the next song in the queue, which the computer prepares without delaying a tap.
    /// `patient` is for a copy asked for by name, which the computer then waits longer for.
    /// `wanted` is the copy a playlist downloads, whatever was chosen for playing; an ordinary one is always Opus.
    /// `late` is for a song someone waits to hear: it is ready as soon as its audio is, and `PreparedTrack.detailsPending`
    /// says that its lyrics follow. Servers before 1.8 ignore it.
    func resolve(_ link: String, prefetch: Bool = false, patient: Bool = false, as wanted: LosslessPolicy.Copy? = nil,
                 late: Bool = false) async throws -> PreparedTrack {
        var post = request("resolve", timeout: 20)
        post.httpMethod = "POST"
        post.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = ["url": link]
        if prefetch { body["prefetch"] = true }
        if late { body["late"] = true }
        if late, isOnline { body["cover"] = false }  // most of the answer: it comes with the details, while the song starts
        if await OpusSupport.playable {  // AAC when the iPhone can't play Opus
            let chosen = StreamFormat.chosen
            body["audio"] = (wanted != nil && chosen == .aac ? .opus : chosen).rawValue
        }
        let copy = wanted ?? LosslessPolicy.copy(for: TrackID.key(for: link))
        let atmos = (copy == .atmos || copy == nil) && LosslessPolicy.atmosAllowedNow
        // Sources are asked for Dolby Atmos only for a song it was chosen for: each time uses up part of their limits.
        let spatial = atmos && copy == .atmos
        if atmos { body["atmos"] = true }
        if spatial { body["spatial"] = true }
        if copy == .lossless && LosslessPolicy.allowedNow || spatial {
            // The music folder's file, if one matches, or a source's. For Dolby Atmos too: sources are only asked with it.
            body["lossless"] = true
            if patient { body["wait"] = true }
            if let codec = LosslessPolicy.codec { body["losslessCodec"] = codec }  // servers that send one format ignore it
        }
        post.httpBody = try JSONSerialization.data(withJSONObject: body)
        return try JSONDecoder().decode(PreparedTrack.self, from: try await send(post))
    }

    /// The track's stage. With `wait`, the computer answers as soon as the stage changes, or after that
    /// many seconds (servers before 1.4.2 answer at once). With `details` it waits for the details of a song that
    /// is ready instead. `late` leaves the cover out when away from home, as in `resolve`.
    func status(_ key: String, wait: Int = 0, details: Bool = false, late: Bool = false) async throws -> PreparedTrack {
        var get = request("tracks/\(key)", timeout: TimeInterval(15 + wait))
        var items: [URLQueryItem] = []
        if wait > 0 { items.append(URLQueryItem(name: "wait", value: String(wait))) }
        if details { items.append(URLQueryItem(name: "details", value: "1")) }
        if late, isOnline { items.append(URLQueryItem(name: "cover", value: "0")) }
        if !items.isEmpty { get.url = get.url?.appending(queryItems: items) }
        return try JSONDecoder().decode(PreparedTrack.self, from: try await send(get, in: wait > 0 ? Self.waiting : .shared))
    }

    /// A ready song with the details that were still being looked up, waiting for them up to 20 seconds.
    func withDetails(_ state: PreparedTrack) async -> PreparedTrack {
        guard state.detailsPending == true, let full = try? await status(state.key, wait: 20, details: true),
              full.stage == "ready" else { return state }
        return full
    }

    /// Lets the computer start finding a song's audio, artwork and lyrics before it is tapped. Best effort:
    /// failures, and servers without this route, are ignored.
    func lookup(_ link: String) async {
        var post = request("lookup", timeout: 10)
        post.httpMethod = "POST"
        post.setValue("application/json", forHTTPHeaderField: "Content-Type")
        post.httpBody = try? JSONSerialization.data(withJSONObject: ["url": link])
        _ = try? await URLSession.shared.data(for: post)
    }

    /// GET /artist: an artist's page, by YouTube Music channel ID, or found by name and one of their songs.
    func artist(name: String, id: String?, song: String?) async throws -> ArtistPage {
        try await page("artist", ["id": id, "name": name, "song": song])
    }

    /// GET /album: an album, EP or single, by YouTube Music ID, or found by title, artist and one of its songs.
    func album(title: String, artist: String?, id: String?, song: String?, duration: Double?) async throws -> AlbumPage {
        try await page("album", ["id": id, "title": title, "artist": artist, "song": song,
                                 "duration": duration.map { String(format: "%.0f", $0) }])
    }

    /// GET /playlist: a YouTube Music playlist and its songs, in the form of an album page. Servers before 1.6.6 answer 404.
    func playlist(id: String) async throws -> AlbumPage {
        try await page("playlist", ["id": id])
    }

    /// GET /album/cover: the clean edition's cover, or nil.
    func cleanCover(album: String, artist: String) async -> Data? {
        var get = request("album/cover", timeout: 15)
        get.url = get.url?.appending(queryItems: [URLQueryItem(name: "album", value: album), URLQueryItem(name: "artist", value: artist)])
        return try? await send(get)
    }

    /// GET /album/motion: the album's Apple Music animated artwork, or nil when it has none or the computer
    /// can't be reached. Waits while the computer is still looking.
    func albumMotion(album: String, artist: String, songs: [String] = [], duration: Double? = nil) async -> Data? {
        let end = Date.now + 60
        while Date.now < end {
            var get = request("album/motion", timeout: 40)
            var items = [URLQueryItem(name: "album", value: album), URLQueryItem(name: "artist", value: artist),
                         URLQueryItem(name: "wait", value: "20")]
            items += songs.map { URLQueryItem(name: "single", value: $0) }
            if let duration { items.append(URLQueryItem(name: "duration", value: String(duration))) }
            get.url = get.url?.appending(queryItems: items)
            let asked = Date.now
            guard let (data, response) = try? await Self.waiting.data(for: get),
                  let status = (response as? HTTPURLResponse)?.statusCode else { return nil }
            if status == 200 { return data }
            guard status == 202 else { return nil }
            if Date.now.timeIntervalSince(asked) < 1 { try? await Task.sleep(for: .seconds(1.5)) }
            if Task.isCancelled { return nil }
        }
        return nil
    }

    private func page<Page: Decodable>(_ path: String, _ fields: [String: String?]) async throws -> Page {
        var get = request(path, timeout: 30)
        let items = fields.compactMap { field in field.value.map { URLQueryItem(name: field.key, value: $0) } }
        get.url = get.url?.appending(queryItems: items)
        return try JSONDecoder().decode(Page.self, from: try await send(get))
    }

    // MARK: Sources

    /// GET /sources. Every change below answers with the whole list too.
    func sources() async throws -> SourceList {
        try await sourceAnswer(request("sources", timeout: 15))
    }

    func addSource(_ url: String, name: String) async throws -> SourceList {
        try await changeSources("sources", ["url": url, "name": name])
    }

    func updateSource(_ id: String, name: String? = nil, enabled: Bool? = nil) async throws -> SourceList {
        var body: [String: Any] = ["id": id]
        body["name"] = name
        body["enabled"] = enabled
        return try await changeSources("sources/update", body)
    }

    /// The order the computer asks the sources in.
    func orderSources(_ ids: [String]) async throws -> SourceList {
        try await changeSources("sources/order", ["ids": ids])
    }

    /// Has the computer fetch a Dolby Atmos song from this source. That can take a minute.
    func checkAtmos(_ id: String) async throws -> SourceList {
        try await changeSources("sources/atmos", ["id": id], timeout: 95)
    }

    /// The order the computer asks the checked sources for Dolby Atmos in.
    func orderAtmosSources(_ ids: [String]) async throws -> SourceList {
        try await changeSources("sources/atmos/order", ["ids": ids])
    }

    func setSourceMode(_ mode: String) async throws -> SourceList {
        try await changeSources("sources/update", ["mode": mode])
    }

    func testSource(_ id: String) async throws -> SourceList {
        try await changeSources("sources/test", ["id": id])
    }

    func removeSource(_ id: String) async throws -> SourceList {
        try await changeSources("sources/remove", ["id": id])
    }

    /// Reads a manifest without adding the source.
    func testSource(url: String) async throws -> SourceManifest {
        struct Answer: Decodable { var manifest: SourceManifest }
        let answer: Answer = try await changeSources("sources/test", ["url": url])
        return answer.manifest
    }

    private func changeSources<Answer: Decodable>(_ path: String, _ body: [String: Any], timeout: TimeInterval = 30) async throws -> Answer {
        var post = request(path, timeout: timeout)
        post.httpMethod = "POST"
        post.setValue("application/json", forHTTPHeaderField: "Content-Type")
        post.httpBody = try JSONSerialization.data(withJSONObject: body)
        return try await sourceAnswer(post)
    }

    private func sourceAnswer<Answer: Decodable>(_ request: URLRequest) async throws -> Answer {
        do {
            return try JSONDecoder().decode(Answer.self, from: try await send(request))
        } catch let error as ServerError where error.code == "server_outdated" {
            throw ServerError(message: "The GlassRip server on your computer is too old for sources. Update it as the README describes, then try again.",
                              detail: error.detail, code: error.code)
        }
    }

    func streamURL(_ key: String) -> URL { base.appending(path: "stream/\(key)") }

    /// Small files from the computer, such as search artwork (`art/<key>`).
    func data(path: String) async throws -> Data {
        try await send(request(path, timeout: 15))
    }

    private func send(_ request: URLRequest, in session: URLSession = .shared) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let error = Self.serverError(status: status, data: data)
            if error.code == "not_found" {  // a route this server doesn't have
                throw ServerError(message: "The GlassRip server on your computer is too old to stream. Update it as the README describes, then try again.",
                                  detail: error.message, code: "server_outdated")
            }
            throw error
        }
        return data
    }

    static func serverError(status: Int, data: Data) -> ServerError {
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let message = json?["error"] as? String ?? "The computer answered with HTTP \(status)."
        var detail = json?["detail"] as? String
        if detail == nil, json == nil, let text = String(data: data.prefix(300), encoding: .utf8), !text.isEmpty {
            detail = text
        }
        return ServerError(message: message, detail: detail, code: json?["code"] as? String)
    }

    /// An away-from-home address without its key: GlassRip can only try the address at home, which
    /// times out off Wi-Fi. Saying so beats "took too long".
    static var missingAwayKey: Bool {
        let defaults = UserDefaults.standard
        let address = (defaults.string(forKey: "onlineAddress") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let key = (defaults.string(forKey: "onlineKey") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return !address.isEmpty && key.isEmpty
    }

    static let missingAwayKeyMessage = "Couldn't reach the computer at home, and the away-from-home key is missing. "
        + "In GlassRip on your computer, open Away from Home, then scan its code with Scan QR in Settings here."

    /// Turns networking errors into guidance without hiding the original error.
    static func describe(_ error: Error) -> Notice {
        if let error = error as? ServerError { return error.notice }
        guard let urlError = error as? URLError else {
            return Notice(kind: .error, message: error.localizedDescription, detail: String(describing: error))
        }
        let detail = "\(urlError.localizedDescription) (URLError \(urlError.code.rawValue))"
        if String(describing: urlError.userInfo).contains("Local network prohibited") {
            return Notice(kind: .error,
                          message: "iOS is blocking local network access. Turn on GlassRip in Settings › Privacy & Security › Local Network.",
                          detail: detail)
        }
        switch urlError.code {
        case .timedOut where missingAwayKey, .cannotConnectToHost where missingAwayKey, .cannotFindHost where missingAwayKey:
            return Notice(kind: .error, message: missingAwayKeyMessage, detail: detail)
        case .timedOut:
            return Notice(kind: .error, message: "The computer took too long to answer.", detail: detail)
        case .cannotConnectToHost, .cannotFindHost, .networkConnectionLost, .notConnectedToInternet, .dnsLookupFailed:
            return Notice(kind: .error,
                          message: "Couldn't reach the computer. Check that GlassRip is running there. At home, use the same Wi-Fi, turn on Local Network access for GlassRip, and allow Python through the firewall. Elsewhere, the computer must be on with Away from Home turned on.",
                          detail: detail)
        case .cancelled:
            return Notice(kind: .warning, message: "Cancelled.", detail: detail)
        default:
            return Notice(kind: .error, message: urlError.localizedDescription, detail: detail)
        }
    }
}
