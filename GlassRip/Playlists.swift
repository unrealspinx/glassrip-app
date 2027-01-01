import Foundation
import Observation
import UIKit

/// A song in a playlist. It is there before the computer has found it, and stays when its file is deleted.
struct PlaylistSong: Codable, Identifiable, Hashable {
    var id = UUID()
    var listed: ListedSong
    /// The song on YouTube Music, once the computer has found it.
    var found: SearchResult?
    /// The computer looked and YouTube Music doesn't have it.
    var notFound: Bool?
    /// A saved file's name, for a song that came from no link.
    var file: String?
    /// Its download was deleted in the Library, so it isn't downloaded by itself again.
    var skipped: Bool?
    /// How often its download failed. After three times it waits to be asked for.
    var failures: Int?
    /// The computer looked and has no lossless copy.
    var noLossless: Bool?
    var added = Date.now

    init(listed: ListedSong) { self.listed = listed }

    init(_ result: SearchResult) {
        listed = ListedSong(title: result.displayTitle, artists: result.artists ?? [], album: result.album,
                            duration: result.duration, explicit: result.explicit)
        found = result
    }

    init(_ track: Track) {
        let artists = track.info.artists ?? track.artist.map { [$0] } ?? []
        listed = ListedSong(title: track.title, artists: artists, album: track.album, duration: track.info.duration, explicit: track.info.explicit)
        if let key = track.key, let link = track.info.sourceURL {
            found = SearchResult(key: key, url: link, title: track.title, artists: artists, album: track.album,
                                 duration: track.info.duration, explicit: track.info.explicit, source: track.info.provider)
        } else {
            file = track.fileName
        }
    }
}

/// A playlist on this iPhone: made here, or brought over from Spotify, YouTube Music or a list of songs.
struct Playlist: Codable, Identifiable, Equatable {
    enum Order: String, Codable, CaseIterable, Identifiable {
        case list, title, artist, album, added, length
        var id: String { rawValue }
        var name: String {
            switch self {
            case .list: "Playlist Order"
            case .title: "Title"
            case .artist: "Artist"
            case .album: "Album"
            case .added: "Date Added"
            case .length: "Length"
            }
        }
    }

    var id = UUID()
    var name: String
    var created = Date.now
    var owner: String?
    var link: String?
    var songs: [PlaylistSong] = []
    /// The picture's file beside this playlist's own, and how many covers it was made of (0: a picture of its own).
    var cover: String?
    var covers: Int?
    /// The picture to get from the computer.
    var coverPath: String?
    /// Its downloads are switched from Opus to Lossless, where there is a lossless copy.
    var lossless: Bool?
    var paused: Bool?
    var order: Order?
    var reversed: Bool?
}

/// How the importer was opened: to choose, or for a link or file that is already known.
enum ImportStart: Identifiable, Hashable {
    case choose, link(String), file(URL)
    var id: Self { self }
}

/// The playlists on this iPhone, and the work they need: songs are found through the computer, the picture is made,
/// and every song is downloaded, in Opus. Switching a playlist to Lossless replaces each song's file once its lossless
/// copy is complete. There is no list of things to do: what is missing is worked out each time, so it goes on where it
/// stopped after GlassRip was closed or the computer was off.
///
/// Kept in Application Support/Playlists as `<id>.json` with its picture beside it. The songs' files are in the Library.
@MainActor
@Observable
final class PlaylistStore {
    enum Activity: Equatable {
        case finding(Playlist.ID), downloading(Playlist.ID, PlaylistSong.ID, lossless: Bool)
    }

    private(set) var all: [Playlist] = []
    private(set) var activity: Activity?
    /// Why nothing goes on right now.
    private(set) var problem: Notice?
    /// Raised when a playlist's picture was made or changed.
    private(set) var pictures = 0

    /// What the importer was opened for; nil while it is closed.
    var importing: ImportStart?
    /// Songs waiting for the name of their new playlist. Empty for an empty playlist, nil when none is being made.
    var naming: [PlaylistSong]?

    @ObservationIgnored weak var model: AppModel?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var run = 0
    /// Songs and pictures that didn't work since the last start: not tried again until the next.
    @ObservationIgnored private var tried: Set<UUID> = []
    @ObservationIgnored private var unanswered: [UUID: Int] = [:]
    /// Songs refused one after another. Five in a row aren't the songs' fault: YouTube is probably slowing the computer down.
    @ObservationIgnored private var refused: [(song: PlaylistSong.ID, playlist: Playlist.ID, counted: Bool)] = []
    /// After that, nothing goes on by itself before this time. Try Again does.
    @ObservationIgnored private var restsUntil = Date.distantPast

    private static var folder: URL {
        URL.applicationSupportDirectory.appending(path: "Playlists", directoryHint: .isDirectory)
    }

    subscript(id: Playlist.ID) -> Playlist? { all.first { $0.id == id } }

    // MARK: Keeping

    func load() {
        let files = (try? FileManager.default.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: nil)) ?? []
        let decoder = JSONDecoder()
        all = files.filter { $0.pathExtension == "json" }
            .compactMap { (try? Data(contentsOf: $0)).flatMap { try? decoder.decode(Playlist.self, from: $0) } }
            .sorted { $0.created > $1.created }
    }

    private func save(_ playlist: Playlist) {
        do {
            try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
            try JSONEncoder().encode(playlist).write(to: Self.folder.appending(path: "\(playlist.id.uuidString).json"), options: .atomic)
        } catch {
            model?.showNotice(Notice(kind: .error, message: "“\(playlist.name)” couldn't be saved on this iPhone.", detail: error.localizedDescription))
        }
    }

    private func change(_ id: Playlist.ID, _ edit: (inout Playlist) -> Void) {
        guard let index = all.firstIndex(where: { $0.id == id }) else { return }
        edit(&all[index])
        save(all[index])
    }

    private func change(_ song: PlaylistSong.ID, in id: Playlist.ID, _ edit: (inout PlaylistSong) -> Void) {
        change(id) { playlist in
            if let index = playlist.songs.firstIndex(where: { $0.id == song }) { edit(&playlist.songs[index]) }
        }
    }

    func coverURL(of playlist: Playlist) -> URL? {
        playlist.cover.map { Self.folder.appending(path: $0) }
    }

    // MARK: Changing playlists

    @discardableResult
    func create(_ name: String, songs: [PlaylistSong] = [], owner: String? = nil, link: String? = nil, coverPath: String? = nil) -> Playlist.ID {
        var playlist = Playlist(name: name)
        playlist.songs = songs
        playlist.owner = owner
        playlist.link = link
        playlist.coverPath = coverPath
        all.insert(playlist, at: 0)
        save(playlist)
        restart()
        return playlist.id
    }

    /// Adds songs that aren't in the playlist yet.
    func add(_ songs: [PlaylistSong], to id: Playlist.ID) {
        guard let playlist = self[id] else { return }
        let have = Set(playlist.songs.compactMap { $0.found?.key ?? $0.file })
        let new = songs.filter { song in (song.found?.key ?? song.file).map { !have.contains($0) } ?? true }
        let what = songs.count == 1 ? "“\(songs[0].listed.title)”" : "\(songs.count) songs"
        guard !new.isEmpty else {
            model?.showNotice(Notice(kind: .success, message: "\(what) \(songs.count == 1 ? "is" : "are") already in “\(playlist.name)”."))
            return
        }
        change(id) { playlist in
            playlist.songs += new
            if let covers = playlist.covers, covers > 0, covers < 4 { playlist.covers = nil }  // the picture takes in the new covers
        }
        model?.showNotice(Notice(kind: .success, message: "Added \(what) to “\(playlist.name)”."))
        restart()
    }

    func remove(_ song: PlaylistSong.ID, from id: Playlist.ID) {
        change(id) { playlist in playlist.songs.removeAll { $0.id == song } }
    }

    /// The user picked the song the computer couldn't find, or another version of it.
    func choose(_ result: SearchResult, for song: PlaylistSong.ID, in id: Playlist.ID) {
        change(song, in: id) {
            $0.found = result
            $0.notFound = nil
            $0.file = nil
            $0.skipped = nil
            $0.failures = nil
            $0.noLossless = nil
        }
        restart()
    }

    func rename(_ id: Playlist.ID, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { change(id) { $0.name = name } }
    }

    func setOrder(_ order: Playlist.Order, reversed: Bool, of id: Playlist.ID) {
        change(id) {
            $0.order = order
            $0.reversed = reversed
        }
    }

    func setPaused(_ paused: Bool, _ id: Playlist.ID) {
        change(id) { $0.paused = paused ? true : nil }
        restart()
    }

    /// The download button: everything missing is asked for again, also what failed or was deleted before.
    func downloadAll(_ id: Playlist.ID) {
        change(id) { playlist in
            playlist.paused = nil
            for index in playlist.songs.indices {
                playlist.songs[index].skipped = nil
                playlist.songs[index].failures = nil
            }
        }
        restart()
    }

    func download(_ song: PlaylistSong.ID, in id: Playlist.ID) {
        change(song, in: id) {
            $0.skipped = nil
            $0.failures = nil
        }
        restart()
    }

    /// Off keeps the lossless files that are here; songs added later come in Opus.
    func setLossless(_ on: Bool, _ id: Playlist.ID) {
        change(id) { playlist in
            playlist.lossless = on ? true : nil
            if on {
                playlist.paused = nil
                for index in playlist.songs.indices { playlist.songs[index].noLossless = nil }
            }
        }
        restart()
    }

    func setPicture(_ image: UIImage, of id: Playlist.ID) {
        guard let playlist = self[id] else { return }
        store(image, for: playlist, covers: 0)
    }

    /// The songs' files stay in the Library unless `withSongs`, and even then those another playlist has.
    func delete(_ id: Playlist.ID, withSongs: Bool) {
        guard let playlist = self[id], let model else { return }
        all.removeAll { $0.id == id }
        try? FileManager.default.removeItem(at: Self.folder.appending(path: "\(id.uuidString).json"))
        if let cover = coverURL(of: playlist) { try? FileManager.default.removeItem(at: cover) }
        restart()
        guard withSongs else { return }
        let others = Set(all.flatMap(\.songs).compactMap { model.saved($0)?.id })
        for song in playlist.songs {
            if let track = model.saved(song), track.isSaved, !others.contains(track.id) { model.delete(track) }
        }
    }

    /// A song was deleted in the Library: it isn't downloaded by itself again.
    func songDeleted(_ track: Track) {
        guard let model else { return }
        for playlist in all {
            let gone = Set(playlist.songs.filter { model.saved($0)?.id == track.id }.map(\.id))
            guard !gone.isEmpty else { continue }
            change(playlist.id) { playlist in
                for index in playlist.songs.indices where gone.contains(playlist.songs[index].id) { playlist.songs[index].skipped = true }
            }
        }
    }

    // MARK: Where a playlist stands

    struct Progress: Equatable {
        var songs = 0
        var unfound = 0      // still being looked for
        var missing = 0      // YouTube Music doesn't have them
        var saved = 0
        var lossless = 0
        var noLossless = 0
        var waiting = 0      // will be downloaded
        var failed = 0
    }

    func progress(of playlist: Playlist) -> Progress {
        var progress = Progress(songs: playlist.songs.count)
        guard let model else { return progress }
        for song in playlist.songs {
            if song.found == nil, song.file == nil {
                if song.notFound == true { progress.missing += 1 } else { progress.unfound += 1 }
            } else if let track = model.saved(song), track.isSaved {
                progress.saved += 1
                if track.info.audioQuality?.losslessBadge != nil { progress.lossless += 1 } else if song.noLossless == true { progress.noLossless += 1 }
            } else if (song.failures ?? 0) >= 3 {
                progress.failed += 1
            } else if song.skipped != true {
                progress.waiting += 1
            }
        }
        return progress
    }

    // MARK: The work

    /// Goes on with whatever is missing. Does nothing while it is already at it.
    func resume() {
        guard work == nil, !all.isEmpty, model?.client != nil, Date.now >= restsUntil else { return }
        restart()
    }

    private func restart() {
        work?.cancel()
        run += 1
        tried = []
        unanswered = [:]
        refused = []
        restsUntil = .distantPast
        problem = nil
        activity = nil
        let mine = run
        work = Task { [weak self] in
            await self?.goOn()
            guard let self, self.run == mine else { return }
            self.work = nil
            self.activity = nil
        }
    }

    private func goOn() async {
        var unreachable = 0
        while !Task.isCancelled {
            do {
                guard let model, model.client != nil else { return }
                while model.request != nil || model.bulk != nil || model.isPreparingNext { try await Task.sleep(for: .milliseconds(500)) }  // what was tapped goes first, and the song that plays next
                let went = try await takeStep()
                try Task.checkCancellation()
                unreachable = 0
                problem = nil
                if !went { return }
            } catch {
                if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled { return }
                activity = nil
                problem = ServerClient.describe(error)
                if let error = error as? ServerError, error.code == "server_outdated" {
                    problem = Notice(kind: .error, message: "The GlassRip server on your computer is too old for playlists. Update it, then try again.")
                    return
                }
                guard error is URLError, unreachable < 20 else { return }  // the computer is off or away: look again later
                unreachable += 1
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    /// One thing of what is left: finds some songs, makes a picture or downloads a song. False when nothing is left.
    private func takeStep() async throws -> Bool {
        if try await findSongs() { return true }
        if await makePicture() { return true }
        return try await downloadSong()
    }

    private func findSongs() async throws -> Bool {
        for playlist in all {
            let batch = Array(playlist.songs.lazy.filter { $0.found == nil && $0.file == nil && $0.notFound != true && !self.tried.contains($0.id) }.prefix(20))
            guard !batch.isEmpty, let model else { continue }
            activity = .finding(playlist.id)
            let answers = try await model.reach { try await $0.match(batch.map(\.listed)) }.answer
            try Task.checkCancellation()
            guard answers.count == batch.count else { throw ServerError(message: "The computer's answer didn't fit the songs it was asked for.", code: "bad_match") }
            change(playlist.id) { playlist in
                for (song, answer) in zip(batch, answers) {
                    guard let index = playlist.songs.firstIndex(where: { $0.id == song.id }) else { continue }
                    if let found = answer.song {
                        playlist.songs[index].found = found
                    } else if answer.retry != true {
                        playlist.songs[index].notFound = true
                    }
                }
            }
            for (song, answer) in zip(batch, answers) where answer.retry == true {  // the computer couldn't ask: that isn't "not found"
                unanswered[song.id, default: 0] += 1
                if unanswered[song.id, default: 0] >= 3 { tried.insert(song.id) }
            }
            if answers.contains(where: { $0.retry == true }) { try await Task.sleep(for: .seconds(2)) }
            return true
        }
        return false
    }

    // MARK: Pictures

    private func makePicture() async -> Bool {
        guard let model, let playlist = all.first(where: { ($0.cover == nil || $0.covers == nil) && !$0.songs.isEmpty && !tried.contains($0.id) }) else { return false }
        tried.insert(playlist.id)
        if let path = playlist.coverPath, let image = await PageImages.fetch(path, client: model.client) {
            store(image, for: playlist, covers: 0)
            return true
        }
        var albums = Set<String>(), images: [UIImage] = []
        for song in playlist.songs where images.count < 4 {
            let album = Names.plain(song.found?.album ?? song.listed.album ?? song.listed.title)
            guard !Task.isCancelled, !albums.contains(album) else { continue }
            var image = PageImages.local(model.saved(song)?.artworkURL)
            if image == nil, let path = song.found?.cover ?? song.found?.artwork { image = await PageImages.fetch(path, client: model.client) }
            guard let image else { continue }
            albums.insert(album)
            images.append(image)
        }
        guard !images.isEmpty, !Task.isCancelled, self[playlist.id] != nil else { return true }
        store(Self.mosaic(images), for: playlist, covers: images.count)
        return true
    }

    /// Four covers in a square, or the first one alone when there are fewer.
    static func mosaic(_ images: [UIImage]) -> UIImage {
        let side: CGFloat = 1200
        let shown = images.count >= 4 ? Array(images.prefix(4)) : Array(images.prefix(1))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { context in
            let part = shown.count == 4 ? side / 2 : side
            for (index, image) in shown.enumerated() {
                let cell = CGRect(x: CGFloat(index % 2) * part, y: CGFloat(index / 2) * part, width: part, height: part)
                let scale = max(part / image.size.width, part / image.size.height)
                let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
                context.cgContext.saveGState()
                context.cgContext.clip(to: cell)
                image.draw(in: CGRect(x: cell.midX - size.width / 2, y: cell.midY - size.height / 2, width: size.width, height: size.height))
                context.cgContext.restoreGState()
            }
        }
    }

    private func store(_ image: UIImage, for playlist: Playlist, covers: Int) {
        let limit: CGFloat = 1400
        let longest = max(image.size.width, image.size.height) * image.scale
        let small = longest > limit ? image.preparingThumbnail(of: CGSize(width: image.size.width * limit / longest, height: image.size.height * limit / longest)) ?? image : image
        guard let data = small.jpegData(compressionQuality: 0.9) else { return }
        // A new name each time, so no cached picture of the old one is shown.
        let name = "\(playlist.id.uuidString)-\(UUID().uuidString.prefix(6)).jpg"
        guard (try? data.write(to: Self.folder.appending(path: name), options: .atomic)) != nil else { return }
        if let old = coverURL(of: playlist) { try? FileManager.default.removeItem(at: old) }
        change(playlist.id) {
            $0.cover = name
            $0.covers = covers
        }
        pictures += 1
    }

    // MARK: Downloads

    private struct Job {
        var playlist: Playlist.ID
        var song: PlaylistSong
        var result: SearchResult
        /// The Opus file the lossless copy takes the place of.
        var replacing: Track?
        var lossless: Bool
    }

    /// The next song to download: every missing one first, then the ones to switch to Lossless.
    private func nextJob() -> Job? {
        guard let model else { return nil }
        var switches: Job?
        for playlist in all where playlist.paused != true {
            let lossless = playlist.lossless == true && LosslessPolicy.allowedNow
            for song in playlist.songs {
                guard let result = song.found, !tried.contains(song.id), (song.failures ?? 0) < 3 else { continue }
                let wanted = lossless && song.noLossless != true
                if let track = model.saved(song) {
                    guard track.isSaved else { continue }  // streaming right now: looked at again when the next song starts
                    if switches == nil, wanted, track.info.audioQuality?.losslessBadge == nil {
                        switches = Job(playlist: playlist.id, song: song, result: result, replacing: track, lossless: true)
                    }
                } else if song.skipped != true {
                    return Job(playlist: playlist.id, song: song, result: result, replacing: nil, lossless: wanted)
                }
            }
        }
        return switches
    }

    private func downloadSong() async throws -> Bool {
        guard let job = nextJob(), let model else { return false }
        activity = .downloading(job.playlist, job.song.id, lossless: job.lossless)
        do {
            try await download(job, model: model)
            refused = []
        } catch let error as ServerError where error.code != "bad_token" && error.code != "server_outdated" {
            Diagnostics.log("playlist: \(job.result.key) failed: \(error.message)")
            tried.insert(job.song.id)
            if job.replacing == nil { change(job.song.id, in: job.playlist) { $0.failures = ($0.failures ?? 0) + 1 } }
            refused.append((job.song.id, job.playlist, job.replacing == nil))
            if refused.count >= 5 {
                for entry in refused where entry.counted { change(entry.song, in: entry.playlist) { $0.failures = max(0, ($0.failures ?? 1) - 1) } }
                restsUntil = .now + 15 * 60
                throw error
            }
        }
        return true
    }

    private func download(_ job: Job, model: AppModel) async throws {
        let reached = try await model.reach {
            try await $0.resolve(job.result.url, prefetch: true, patient: job.lossless, as: job.lossless ? .lossless : .ordinary)
        }
        var state = reached.answer
        guard TrackID.isValid(state.key) else { throw ServerError(message: "The computer answered with an unexpected track ID.", code: "bad_key") }
        while state.stage != "ready" {
            if state.stage == "failed" {
                throw ServerError(message: state.error ?? "The computer couldn't prepare this song.", detail: state.detail, code: state.code)
            }
            try Task.checkCancellation()
            state = try await model.nextStatus(after: state, client: reached.client)
        }
        if job.lossless, state.audioQuality?.losslessBadge == nil {  // the computer answers with the ordinary copy when there is no other
            change(job.song.id, in: job.playlist) { $0.noLossless = true }
            if job.replacing != nil { return }
        }
        guard let size = state.size, size > 0 else { throw ServerError(message: "The computer didn't say how large the audio is.", code: "bad_size") }
        let file = try await reached.client.download(state.key, size: size)
        defer { try? FileManager.default.removeItem(at: file) }  // does nothing once it was moved
        try Task.checkCancellation()
        if let old = job.replacing {
            try await replace(old, with: file, state: state, model: model)
        } else {
            guard model.track(forKey: state.key) == nil else { return }  // downloaded in the player meanwhile
            var info = state.info
            info.trackKey = state.key
            info.dateAdded = .now
            let saved = try Library.save(audioAt: file, as: state.filename ?? "Track.m4a", info: info,
                                         syncedLyrics: state.lyrics?.synced, artwork: state.artworkData)
            Diagnostics.log("playlist: saved \(state.key) as \(saved.lastPathComponent), \(state.audioQuality?.label ?? "ordinary copy")")
            model.noteSaved(saved)
            Task { await model.saveMotion(from: "tracks/\(state.key)/motion", for: saved, client: reached.client) }
        }
    }

    /// The Opus file goes only now that the whole lossless one is here. A song that is playing is left to finish.
    private func replace(_ old: Track, with file: URL, state: PreparedTrack, model: AppModel) async throws {
        while model.player.isPlaying, model.player.isCurrent(old) { try await Task.sleep(for: .seconds(1)) }
        guard let track = model.tracks.first(where: { $0.id == old.id }) else { return }  // deleted meanwhile
        let audio = try Library.replace(track, with: file, named: state.filename ?? track.fileName, quality: state.audioQuality)
        Diagnostics.log("playlist: \(state.key) is now \(state.audioQuality?.label ?? "lossless")")
        let wasHere = model.player.isCurrent(track)
        model.noteSaved(audio, insteadOf: track)
        guard let new = model.tracks.first(where: { $0.audioURL == audio }) else { return }
        if wasHere { model.player.swap(to: new) } else { model.player.refile(track, as: new) }  // paused: goes on with the new file
    }
}

extension PlaylistSong {
    /// A song on an album's or artist's page. Nil for one that can't be played.
    init?(_ song: PageSong) {
        if let result = song.result { self.init(result) } else if let saved = song.saved { self.init(saved) } else { return nil }
    }
}

extension AppModel {
    /// The copy of a playlist's song on this iPhone: saved, or streaming now.
    func saved(_ song: PlaylistSong) -> Track? {
        if let result = song.found { return savedTrack(for: result) }
        return song.file.flatMap { file in tracks.first { $0.fileName == file } }
    }
}
