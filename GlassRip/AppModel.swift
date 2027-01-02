import Foundation
import Observation
import UIKit

/// Something the user asked to play that isn't playing yet, because the computer is preparing it.
struct PlayRequest: Equatable {
    enum Stage: Equatable {
        case contacting, queued, downloading, metadata, starting

        var title: String {
            switch self {
            case .contacting: "Contacting your computer…"
            case .queued: "Preparing · waiting for another track…"
            case .downloading: "Preparing · downloading and converting…"
            case .metadata: "Preparing · fetching artwork and lyrics…"
            case .starting: "Starting stream…"
            }
        }
    }

    let id = UUID()
    var key: String?
    var title: String
    var artist: String?
    var artworkPath: String?
    var stage = Stage.contacting
    var failure: Notice?
    /// Plays after the song that was playing, instead of replacing the queue.
    var continuing = false
    /// A song that is already in the queue and is being sent again: it takes the old entry's place.
    var replacing: Track?
}

/// A track that is streaming. It joins the library only if Download was chosen (`AppModel.downloadKeys`),
/// once every byte has arrived.
struct SavingItem: Identifiable {
    var track: Track
    var received: Int64 = 0
    var total: Int64
    var syncedLyrics: String?
    var artwork: (data: Data, ext: String)?

    var id: String { track.id }
    var fraction: Double { total > 0 ? min(1, Double(received) / Double(total)) : 0 }
}

/// Library, streaming and playback state.
///
/// Playing something not saved yet: POST /resolve, ask GET /tracks/<key>?wait= (answered when the
/// stage changes) until the computer has it ready, then a StreamDownload feeds AVPlayer and writes the
/// file at the same time. Streaming saves nothing: a finished stream stays playable in `streamed`
/// (the current song and the last two) and is then discarded. Download in the player's menu adds the
/// key to `downloadKeys`; the file then moves into the library with its sidecars, at once if every byte
/// has arrived, otherwise when it has. Saved tracks never contact the computer.
///
/// A song starts as soon as its audio is ready. Its lyrics, and now and then its names or cover, follow while it
/// plays (`Track.detailsPending`); a download waits for them.
///
/// A song picked on an album or playlist continues into the songs after it (`upNext`). When little is left
/// to play, the computer names similar songs, which follow (`autoplay`). Only the very next song is prepared
/// ahead: once the current transfer is done it is sent to the iPhone too ("prefetch").
@MainActor
@Observable
final class AppModel {
    let player: Player
    let route = ServerRoute()
    let playlists = PlaylistStore()
    let recents = Recents()
    private(set) var tracks: [Track] = []
    /// Links the computer was already asked to prepare ahead of a tap.
    private var askedToPrepare: Set<String> = []
    private(set) var saving: [SavingItem] = []
    /// Songs Download was chosen for: saved to the library once every byte has arrived.
    private(set) var downloadKeys: Set<String> = []
    /// Finished streams not downloaded: playable, and downloadable at once, until they drop out.
    private(set) var streamed: [String: Streamed] = [:]
    /// The lossless formats the computer said it can send when last asked; ALAC until it says otherwise.
    private(set) var losslessCodecs = ["alac"]
    private(set) var request: PlayRequest?
    private(set) var notice: Notice?
    private(set) var isChecking = false
    private(set) var connectionNotice: Notice?
    private(set) var updateProgress: String?
    private(set) var updateNotice: Notice?

    @ObservationIgnored private var downloads: [String: StreamDownload] = [:]
    @ObservationIgnored private var requestTask: Task<Void, Never>?
    /// The songs after the one playing on the page it was picked from, played next.
    private(set) var upNext: [SearchResult] = []
    /// Similar songs the computer named, played when everything else has been.
    private(set) var autoplay: [SearchResult] = []
    static let autoplayKey = "autoplay"
    @ObservationIgnored private var autoplayTask: Task<Void, Never>?
    /// Songs played since the app opened: Autoplay doesn't pick them again.
    @ObservationIgnored private var heard: Set<String> = []
    /// The link Autoplay is starting, and how many it has skipped in a row because they couldn't be prepared.
    @ObservationIgnored private var autoplayLink: String?
    @ObservationIgnored private var autoplaySkips = 0
    /// Play Next and Add to Queue, before everything else that follows the song playing.
    private(set) var queued: [QueuedSong] = []
    /// Saved songs by their title without brackets, so matching a song to its saved copy needs no scan.
    @ObservationIgnored private var titleIndex: [String: [Track]] = [:]
    @ObservationIgnored private var keyIndex: [String: Track] = [:]
    /// Download All: one song at a time, in the order of the page.
    private(set) var bulk: BulkSave?
    @ObservationIgnored private var bulkTask: Task<Void, Never>?
    @ObservationIgnored private var bulkKey: String?
    @ObservationIgnored private var prefetches: [String: Prefetch] = [:]
    @ObservationIgnored private var prefetchTask: Task<Void, Never>?
    @ObservationIgnored private var prefetching = 0
    /// The song that plays next is being prepared or sent: playlists wait for it.
    var isPreparingNext: Bool { prefetching > 0 }

    /// The song whose other copy is being fetched after the Lossless or Dolby Atmos switch, and why that didn't work.
    private(set) var copySwitching: String?
    var copyNotice: Notice?
    @ObservationIgnored private var copyTask: Task<Void, Never>?
    @ObservationIgnored private var motionRequests: Set<String> = []  // songs whose animated artwork is being waited for
    /// Songs being played with one of the buttons in their row.
    @ObservationIgnored private var askedCopies: Set<String> = []

    /// A finished stream that wasn't downloaded. Its transfer keeps serving the player from `part`.
    struct Streamed {
        var item: SavingItem
        var download: StreamDownload
        var part: URL
        var finished = Date.now
    }

    /// The next song, sent to the iPhone before it is played. `done` is the complete file.
    private struct Prefetch {
        var item: SavingItem
        var download: StreamDownload
        var done: URL?
    }

    /// One for the whole app. SwiftUI may make a view's struct again at any time, and a second model would empty the
    /// folder the song playing keeps its cover and lyrics in.
    static let shared = AppModel()

    private init() {
        player = Player()
        Diagnostics.log("app model made")  // once for each launch
        Library.clearIncomplete()  // leftovers of transfers cut short by quitting the app
        playlists.model = self
        player.heard = { track, listened, duration, started in ListenBrainz.shared.heard(track, listened: listened, of: duration, since: started) }
        player.streamProvider = { [weak self] track in
            guard let self, let key = track.key else { return nil }
            return self.downloads[key] ?? self.streamed[key]?.download
        }
        player.hasQueued = { [weak self] in self?.queued.isEmpty == false }
        player.playQueued = { [weak self] in self?.playNextQueued() ?? false }
        player.hasMoreAfterQueue = { [weak self] in
            guard let self else { return false }
            return !self.upNext.isEmpty || !self.autoplay.isEmpty
        }
        player.trackStarted = { [weak self] in self?.trackStarted($0) }
        player.playAfterQueue = { [weak self] in self?.playNextResult() }
        player.restartStream = { [weak self] track in
            guard let self, let link = track.info.sourceURL, self.client != nil else { return false }
            self.start(key: track.key, link: link, title: track.title, artist: track.artist, artworkPath: nil, replacing: track)
            return true
        }
    }

    /// The computer, at the address that works now.
    var client: ServerClient? { route.client }

    /// Sends a request to the computer, and once more to its other address if the first can't be reached.
    /// Returns the client that worked, for the requests that follow.
    func reach<Answer>(_ send: (ServerClient) async throws -> Answer) async throws -> (answer: Answer, client: ServerClient) {
        guard let client = await route.settled() else {
            throw ServerError(message: "Set your computer's address in Settings first.")
        }
        do {
            return (try await send(client), client)
        } catch let error as URLError where error.code != .cancelled {
            guard let other = await route.alternative(to: client) else { throw error }
            return (try await send(other), other)
        }
    }

    func reload() {
        tracks = Library.load()
        index()
    }

    /// One more song is saved, or a song's file was replaced: the others aren't read again.
    func noteSaved(_ audio: URL, insteadOf old: Track? = nil) {
        let track = Library.track(for: audio)
        if let old, let at = tracks.firstIndex(where: { $0.id == old.id }) { tracks[at] = track } else { tracks.insert(track, at: 0) }
        index()
    }

    private func index() {
        titleIndex = Dictionary(grouping: tracks) { Names.baseTitle($0.title) }
        keyIndex = Dictionary(tracks.compactMap { track in track.key.map { ($0, track) } }) { first, _ in first }
        player.sync(with: tracks + saving.map(\.track) + streamed.values.map(\.item.track))
    }

    func track(forKey key: String?) -> Track? {
        guard let key, !tracks.isEmpty else { return nil }  // reading `tracks` also keeps the screens up to date: they don't see the index
        return keyIndex[key]
    }

    /// The key of a pasted link. A JioSaavn link is recognized once its song is saved.
    func key(forLink link: String) -> String? {
        if let key = TrackID.key(for: link) { return key }
        guard let token = TrackID.jioSaavnToken(link) else { return nil }
        return tracks.first { TrackID.jioSaavnToken($0.info.sourceURL) == token }?.key
    }

    func savingItem(forKey key: String?) -> SavingItem? {
        guard let key else { return nil }
        return saving.first { $0.track.key == key } ?? streamed[key]?.item
    }

    /// A streamed song's cover and lyrics are files that iOS may clear away. Any that are gone are written again.
    func restoreDetails(of track: Track) {
        guard !track.isSaved, let key = track.key, let item = savingItem(forKey: key),
              (try? Library.incompleteFolder(for: key)) != nil else { return }
        var restored = false
        if let cover = item.track.artworkURL, !Library.exists(cover), let data = item.artwork?.data {
            restored = (try? data.write(to: cover, options: .atomic)) != nil || restored
        }
        if let lyrics = item.track.lrcURL, !Library.exists(lyrics), let text = item.syncedLyrics {
            restored = (try? Data(text.utf8).write(to: lyrics, options: .atomic)) != nil || restored
        }
        guard restored else { return }
        ArtworkChanges.shared.count += 1
        Diagnostics.log("details of \(key): written again, their files were gone")
    }

    /// Whether Download was chosen for this song and it is still arriving.
    func isDownloading(_ key: String?) -> Bool {
        guard let key else { return false }
        return downloadKeys.contains(key) && (saving.contains { $0.track.key == key } || streamed[key] != nil)
    }

    /// Whether Download can keep this streaming song: it is arriving or has arrived, and isn't saved.
    func canDownload(_ track: Track) -> Bool {
        guard !track.isSaved, let key = track.key, self.track(forKey: key) == nil else { return false }
        return streamed[key] != nil || saving.contains { $0.track.key == key }
    }

    func showNotice(_ notice: Notice?) {
        self.notice = notice
    }

    // MARK: Playing

    /// Plays a search result, then the results after it.
    func play(_ result: SearchResult, in results: [SearchResult] = []) {
        upNext = results.firstIndex(of: result).map { Array(results[($0 + 1)...]) } ?? []
        queued = []
        clearAutoplay()
        start(result)
    }

    /// `continuing`: the song follows the one playing, so the queue stays and Previous goes back to it.
    private func start(_ result: SearchResult, continuing: Bool = false) {
        if let saved = savedTrack(for: result) {  // saved or saving: no computer needed, whatever its key
            cancelRequest()
            discardPrefetches(keeping: saved.key)
            Diagnostics.log("play \(saved.key ?? saved.id): already on this iPhone")
            begin(saved, continuing: continuing)
            return prefetchNext()
        }
        start(key: result.key, link: result.url, title: result.displayTitle, artist: result.artistText,
              artworkPath: result.artwork, continuing: continuing)
    }

    /// Starts a track at once: on its own, or straight after the one playing.
    private func begin(_ track: Track, continuing: Bool, replacing old: Track? = nil) {
        if let old { player.replace(old, with: track) } else if continuing { player.advance(to: track) } else { player.start(track, in: [track]) }
        trimStreamed()
    }

    /// The saved copy of a song from the computer. Songs saved from JioSaavn or Spotify have another
    /// key than the same song on YouTube Music, so a song also matches by title, artist and length.
    func savedTrack(for result: SearchResult) -> Track? {
        if let saved = track(forKey: result.key) ?? savingItem(forKey: result.key)?.track { return saved }
        guard let first = (result.artists ?? []).first.map({ Names.plain($0) }), !first.isEmpty else { return nil }
        let base = Names.baseTitle(result.title)
        let full = Names.plain(result.title)
        guard !base.isEmpty else { return nil }
        return (titleIndex[base] ?? []).first { track in
            let theirs = (track.info.artists ?? track.artist.map { [$0] } ?? []).map { Names.plain($0) }
            guard theirs.contains(first) else { return false }
            if let a = result.duration, let b = track.info.duration, a > 0, b > 0 { return abs(a - b) <= 5 }
            return Names.plain(track.title) == full  // no lengths to compare: "Snooze (Acoustic)" is not "Snooze"
        }
    }

    /// Play Next and Add to Queue: the songs play in this order before the rest of the queue.
    func enqueue(_ song: QueuedSong, next: Bool) {
        enqueue([song], next: next)
    }

    func enqueue(_ songs: [QueuedSong], next: Bool, label: String? = nil) {
        guard !songs.isEmpty else { return }
        var songs = songs
        let name = label ?? songs[0].title
        let startsNow = player.current == nil && request == nil
        if startsNow { playNow(songs.removeFirst()) }  // nothing playing: start the first, queue the rest
        queued.removeAll { songs.contains($0) }
        if next { queued.insert(contentsOf: songs, at: 0) } else { queued.append(contentsOf: songs) }
        prefetchNext()
        if !startsNow || label != nil {
            notice = Notice(kind: .success, message: next ? "“\(name)” plays next." : "Added “\(name)” to the queue.")
        }
    }

    private func playNow(_ song: QueuedSong) {
        switch song {
        case .saved(let track): play(track, in: [track])
        case .result(let result): play(result)
        }
    }

    /// Plays a queued song straight after the current one. False if its saved file is gone.
    @discardableResult
    func playQueued(_ song: QueuedSong) -> Bool {
        switch song {
        case .saved(let old):
            let library: Track? = tracks.first { $0.id == old.id }
            let arriving: Track? = saving.first { $0.id == old.id }?.track
            let finished: Track? = streamed.values.first { $0.item.track.id == old.id }?.item.track
            guard let track = library ?? arriving ?? finished else { return false }
            cancelRequest()
            discardPrefetches(keeping: nil)
            player.advance(to: track)
            prefetchNext()
        case .result(let result):
            start(result, continuing: true)
        }
        return true
    }

    private func playNextQueued() -> Bool {
        while !queued.isEmpty {
            if playQueued(queued.removeFirst()) { return true }
        }
        return false
    }

    /// Tapping a song in the queue plays it now.
    func playQueuedNow(_ song: QueuedSong) {
        queued.removeAll { $0 == song }
        playQueued(song)
    }

    /// Lets the computer look up a song before it is tapped (POST /lookup). Best effort.
    func lookAhead(_ link: String) async {
        let key = TrackID.key(for: link)
        guard let client, track(forKey: key) == nil, key == nil || request?.key != key else { return }
        Diagnostics.log("lookup \(key ?? link): asked")
        await client.lookup(link)
    }

    /// The computer starts preparing a pasted link as soon as it is pasted, so Play only has to download.
    /// Asking again for a link already asked about does nothing.
    func prepareAhead(_ link: String) async {
        guard let key = TrackID.key(for: link), client != nil, track(forKey: key) == nil,
              savingItem(forKey: key) == nil, request?.key != key, askedToPrepare.insert(key).inserted else { return }
        Diagnostics.log("prepare \(key): asked")
        _ = try? await client?.resolve(link, prefetch: true)
    }

    private func playNextResult() {
        if !upNext.isEmpty { return start(upNext.removeFirst(), continuing: true) }
        guard let next = autoplay.first else { return }
        playAutoplay(next)
        autoplayLink = request == nil ? nil : next.url  // being prepared, and nobody picked it
    }

    // MARK: Autoplay

    /// Plays a similar song, then the ones after it.
    func playAutoplay(_ result: SearchResult) {
        guard let index = autoplay.firstIndex(of: result) else { return }
        autoplay.removeFirst(index + 1)
        autoplayLink = nil
        start(result, continuing: true)
    }

    /// Autoplay was turned on or off in the queue.
    func autoplayChanged() {
        clearAutoplay()
        if let current = player.current { findSimilar(to: current) }
        player.queueChanged()
        discardPrefetches(keeping: nextResult?.key)
        prefetchNext()
    }

    private func clearAutoplay() {
        autoplayTask?.cancel()
        autoplayTask = nil
        autoplay = []
        autoplayLink = nil
        autoplaySkips = 0
    }

    private func trackStarted(_ track: Track) {
        heard.insert(Self.songName(track.title, track.info.artists?.first ?? track.artist))
        autoplayLink = nil
        autoplaySkips = 0
        recents.note(track, in: self)
        ListenBrainz.shared.started(track)
        playlists.resume()
        findSimilar(to: track)
        if track.isSaved { prefetchNext() }  // a streamed song does this once it has begun
    }

    /// Asks the computer for songs like this one when fewer than three are left to play. Silent: without an
    /// answer the music ends where it used to.
    private func findSimilar(to track: Track) {
        guard UserDefaults.standard.object(forKey: Self.autoplayKey) as? Bool ?? true, autoplayTask == nil, client != nil,
              queued.count + player.leftInQueue + upNext.count + autoplay.count < 3 else { return }
        autoplayTask = Task {
            do {
                let found = try await reach { try await $0.radio(after: track) }.answer
                guard !Task.isCancelled else { return }
                let coming = (upNext + autoplay).map { Self.songName($0.title, $0.artists?.first) }
                    + player.queue.map { Self.songName($0.title, $0.info.artists?.first ?? $0.artist) }
                let known = heard.union(coming)
                autoplay += found.filter { !known.contains(Self.songName($0.title, $0.artists?.first)) }
                Diagnostics.log("autoplay: \(found.count) similar songs")
                autoplayTask = nil
                player.queueChanged()
                prefetchNext()
            } catch {
                guard !Task.isCancelled else { return }
                Diagnostics.log("autoplay: \(error.localizedDescription)")
                autoplayTask = nil
            }
        }
    }

    private static func songName(_ title: String?, _ artist: String?) -> String {
        Names.baseTitle(title) + "|" + Names.plain(artist)
    }

    /// The song from the computer that plays after this one: the first queued song if it is one, otherwise the
    /// first of `upNext`, then of `autoplay`, unless saved songs are still waiting in the queue.
    private var nextResult: SearchResult? {
        if let first = queued.first {
            if case .result(let result) = first { return result }
            return nil
        }
        return player.hasNextInQueue ? nil : upNext.first ?? autoplay.first
    }

    /// Plays a pasted YouTube, YouTube Music, JioSaavn, Spotify or Tidal link.
    func playLink(_ text: String) {
        let link = TrackID.normalizedLink(text)
        upNext = []
        queued = []
        clearAutoplay()
        start(key: key(forLink: link), link: link, title: "Link", artist: URL(string: link)?.host(), artworkPath: nil)
    }

    /// Plays a saved or saving track from the library and continues through `queue`.
    func play(_ track: Track, in queue: [Track]) {
        cancelRequest()
        upNext = []
        queued = []
        clearAutoplay()
        discardPrefetches(keeping: nil)
        player.start(track, in: queue)
    }

    private func start(key: String?, link: String, title: String, artist: String?, artworkPath: String?,
                       continuing: Bool = false, replacing: Track? = nil) {
        if let key, let prefetched = prefetches.removeValue(forKey: key) {
            cancelRequest()
            return adopt(prefetched, key: key, continuing: continuing, replacing: replacing)
        }
        discardPrefetches(keeping: key)
        if let local = track(forKey: key) {  // saved on iPhone: no computer needed
            cancelRequest()
            Diagnostics.log("play \(local.key ?? local.id): saved on iPhone")
            begin(local, continuing: continuing, replacing: replacing)
            return prefetchNext()
        }
        if let item = savingItem(forKey: key) {  // streaming now, or streamed a moment ago
            cancelRequest()
            begin(item.track, continuing: continuing, replacing: replacing)
            return prefetchNext()
        }
        guard client != nil else {
            notice = Notice(kind: .error, message: "Set your computer's address in Settings first. Saved tracks play without it.")
            return
        }
        cancelRequest()
        notice = nil
        player.pause()
        let request = PlayRequest(key: key, title: title, artist: artist, artworkPath: artworkPath, continuing: continuing, replacing: replacing)
        self.request = request
        requestTask = Task { await prepare(request, link: link) }
    }

    /// Pages on screen with a white cover: the tab bar's selected tab turns black over them.
    var lightPages: Set<UUID> = []

    /// The server is being restarted from Settings, and how that ended.
    private(set) var isRestarting = false
    /// Why a restart failed, shown in an alert. One that worked only shows on the button.
    var restartNotice: Notice? {
        didSet {
            if restartNotice != nil { showRestart(false, fading: false) }
            else if oldValue != nil { showRestart(false, fading: true) }  // the X stays a moment after OK
        }
    }
    /// What the restart button shows: true a check mark, false an X, nil the arrow.
    private(set) var restartResult: Bool?
    @ObservationIgnored private var restartFade: Task<Void, Never>?

    private func showRestart(_ result: Bool?, fading: Bool) {
        restartFade?.cancel()
        restartResult = result
        guard fading else { return }
        restartFade = Task {
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled { restartResult = nil }
        }
    }

    func cancelRequest() {
        requestTask?.cancel()
        requestTask = nil
        request = nil
    }

    private func isActive(_ request: PlayRequest) -> Bool {
        !Task.isCancelled && self.request?.id == request.id
    }

    private func prepare(_ original: PlayRequest, link: String) async {
        let started = Date()
        do {
            let asked = TrackID.key(for: link).map(askedCopies.contains) ?? false
            let reached = try await reach { try await $0.resolve(link, patient: asked, late: true) }
            let client = reached.client
            var state = reached.answer
            guard isActive(original) else { return }
            guard TrackID.isValid(state.key) else {
                throw ServerError(message: "The computer answered with an unexpected track ID.", detail: state.key, code: "bad_key")
            }
            request?.key = state.key
            Diagnostics.log("resolve \(state.key): \(state.stage ?? "?")")
            if let local = track(forKey: state.key) {  // a link that only the computer could identify
                request = nil
                return begin(local, continuing: original.continuing, replacing: original.replacing)
            }
            while state.stage != "ready" {
                if state.stage == "failed" {
                    throw ServerError(message: state.error ?? "The computer couldn't prepare this track.",
                                      detail: state.detail, code: state.code)
                }
                switch state.stage ?? "" {
                case "queued": request?.stage = .queued
                case "metadata": request?.stage = .metadata
                default: request?.stage = .downloading
                }
                if Date().timeIntervalSince(started) > 900 {
                    throw ServerError(message: "Your computer took more than 15 minutes to prepare this track.", code: "timeout")
                }
                state = try await nextStatus(after: state, client: client, late: true)
                guard isActive(original) else { return }
            }
            Diagnostics.log("ready \(state.key) after \(Int(Date().timeIntervalSince(started) * 1000)) ms")
            request?.stage = .starting
            let track = try beginStream(state, client: client, cover: original.artworkPath)
            guard isActive(original) else { return }  // the transfer goes on and still saves the track
            request = nil
            checkCopy(state, title: track.title)
            begin(track, continuing: original.continuing, replacing: original.replacing)
            prefetchNext()
        } catch {
            guard isActive(original) else { return }
            let failure = ServerClient.describe(error)
            if autoplayLink == link, error is ServerError, autoplaySkips < 3, player.hasNext {  // nobody picked it: try the next
                autoplaySkips += 1
                Diagnostics.log("autoplay skipped \(original.title): \(failure.message)")
                return player.next()
            }
            request?.failure = failure
            notice = failure
            Diagnostics.log("request failed: \(failure.message)")
        }
    }

    /// The next stage of a preparation. Waits on the computer for a change; an older server that
    /// answers at once is asked again after a second.
    func nextStatus(after state: PreparedTrack, client: ServerClient, late: Bool = false) async throws -> PreparedTrack {
        let asked = Date()
        let next = try await client.status(state.key, wait: 10, late: late)
        if next.stage == state.stage, Date().timeIntervalSince(asked) < 0.5 {
            try await Task.sleep(for: .seconds(1))
        }
        return next
    }

    /// Starts streaming a prepared track and lists it as saving.
    /// `cover` is the picture the song had in the list it was picked from, for when the song's own is late or missing.
    /// `motion` is the song's animated artwork when it is here already.
    private func beginStream(_ state: PreparedTrack, client: ServerClient, cover: String? = nil, motion: URL? = nil) throws -> Track {
        if let item = savingItem(forKey: state.key) { return item.track }
        var (item, download) = try makeDownload(state, client: client)
        item.track.motionURL = motion
        item.track.detailsPending = state.detailsPending == true
        downloads[state.key] = download
        saving.insert(item, at: 0)
        download.start()
        if motion == nil { Task { await self.streamMotion(state.key, client: client) } }
        Task { await self.fetchLateDetails(state, client: client, listed: cover) }
        return item.track
    }

    /// A song is never held back for its lyrics, so they (and now and then its names and cover) reach the computer
    /// after the song was sent, which says so as soon as they are there. Until then the cover from the list stands in.
    /// A computer before 1.8 doesn't say: it is asked again a few times, for the songs that came without them.
    private func fetchLateDetails(_ sent: PreparedTrack, client: ServerClient, listed: String?) async {
        let noCover = sent.artworkData == nil, noLyrics = (sent.lyrics?.synced ?? "").isEmpty
        let pending = sent.detailsPending == true
        guard noCover || noLyrics || pending else { return }
        defer { if pending { detailsSettled(sent.key) } }
        var standIn: URL?
        if noCover, let listed, let data = try? await client.data(path: listed), UIImage(data: data) != nil,
           let track = savingItem(forKey: sent.key)?.track, track.artworkURL == nil {
            try? applyDetails(track.info, synced: nil, artwork: (data, data.first == 0x89 ? "png" : "jpg"), to: track, key: sent.key)
            standIn = savingItem(forKey: sent.key)?.track.artworkURL
        }
        if pending {
            let end = Date.now + 60
            while Date.now < end, savingItem(forKey: sent.key) != nil {
                guard let late = try? await client.status(sent.key, wait: 20, details: true), late.stage == "ready" else {
                    try? await Task.sleep(for: .seconds(2))  // the connection changed, or the computer restarted
                    continue
                }
                if late.detailsPending == true { continue }
                guard let track = savingItem(forKey: sent.key)?.track else { return }
                Diagnostics.log("details of \(sent.key) arrived after the song")
                let cover = noCover && track.artworkURL == standIn ? late.artworkData : nil
                let synced = track.lrcURL == nil ? late.lyrics?.synced : nil
                try? applyDetails(late.info, synced: synced, artwork: cover, to: track, key: sent.key)
                return
            }
            return
        }
        for wait in [6, 15, 40] {
            try? await Task.sleep(for: .seconds(wait))
            guard let track = savingItem(forKey: sent.key)?.track else { return }
            guard let late = try? await client.status(sent.key), late.stage == "ready" else { continue }
            let cover = noCover && track.artworkURL == standIn ? late.artworkData : nil
            let hasNewLyrics = noLyrics && track.lrcURL == nil && !(late.lyrics?.synced ?? "").isEmpty
            guard cover != nil || hasNewLyrics else { continue }
            Diagnostics.log("details of \(sent.key) arrived late")
            try? applyDetails(late.info, synced: late.lyrics?.synced, artwork: cover, to: track, key: sent.key)
            return
        }
    }

    /// Nothing more is coming for a streaming song: a download that only waited for this is saved now.
    private func detailsSettled(_ key: String) {
        guard savingItem(forKey: key)?.track.detailsPending == true else { return }
        changeStream(key) { $0.track.detailsPending = false }
        if downloadKeys.contains(key), streamed[key] != nil { keepStreamed(key) } else { index() }
    }

    /// A transfer for a prepared track into its Incomplete folder, with its artwork and lyrics beside it. Not started.
    private func makeDownload(_ state: PreparedTrack, client: ServerClient) throws -> (SavingItem, StreamDownload) {
        let key = state.key
        guard let size = state.size, size > 0 else {
            throw ServerError(message: "The computer didn't say how large the audio is.", code: "bad_size")
        }
        let folder = try Library.incompleteFolder(for: key)
        var info = state.info
        info.trackKey = key
        info.dateAdded = .now

        let artwork = state.artworkData
        var artworkURL: URL?
        if let artwork {
            let url = folder.appending(path: "artwork.\(artwork.ext)")
            try? artwork.data.write(to: url, options: .atomic)
            artworkURL = url
        }
        var lrcURL: URL?
        if let synced = state.lyrics?.synced, !synced.isEmpty, LRCParser.fits(synced, duration: info.duration) {
            let url = folder.appending(path: "lyrics.lrc")
            try? Data(synced.utf8).write(to: url, options: .atomic)
            lrcURL = url
        }

        let reserved = Set(saving.map(\.track.fileName) + prefetches.values.map(\.item.track.fileName)
                           + streamed.values.map(\.item.track.fileName))
        let destination = Library.uniqueAudioURL(for: state.filename ?? "Track.m4a", reserved: reserved)
        let track = Track(audioURL: destination, info: info, artworkURL: artworkURL, lrcURL: lrcURL, isSaved: false, key: key)

        let download = StreamDownload(key: key, remote: client.streamURL(key), token: client.token,
                                      partURL: folder.appending(path: "audio.part"), expectedSize: size,
                                      etag: state.etag, contentType: state.contentType, duration: info.duration)
        download.onProgress = { [weak self] received, total in
            MainActor.assumeIsolated { self?.progressed(key, received: received, total: total) }
        }
        download.onFinish = { [weak self] result in
            MainActor.assumeIsolated { self?.finished(key, result) }
        }
        return (SavingItem(track: track, total: size, syncedLyrics: state.lyrics?.synced, artwork: artwork), download)
    }

    // MARK: The next song

    /// Has the computer prepare the next search result, then sends it to the iPhone once the current
    /// track's transfer is done. Silent: a failure here only means the next song starts the usual way.
    private func prefetchNext() {
        prefetchTask?.cancel()
        prefetchTask = nil
        guard let next = nextResult, let client, savedTrack(for: next) == nil,
              prefetches[next.key] == nil, streamed[next.key] == nil else { return }
        prefetchTask = Task { [weak self] in await self?.prefetch(next, client: client) }
    }

    private func prefetch(_ result: SearchResult, client: ServerClient) async {
        prefetching += 1
        defer { prefetching -= 1 }
        do {
            var state = try await client.resolve(result.url, prefetch: true)
            Diagnostics.log("prefetch \(state.key): \(state.stage ?? "?") on the computer")
            while state.stage != "ready" {
                guard state.stage != "failed", !Task.isCancelled else { return }
                state = try await nextStatus(after: state, client: client)
            }
            state = await client.withDetails(state)
            while request != nil || downloads.keys.contains(where: { $0 != bulkKey }) {  // the song being played goes first
                try await Task.sleep(for: .milliseconds(500))
            }
            guard nextResult?.key == state.key, prefetches[state.key] == nil,
                  track(forKey: state.key) == nil, savingItem(forKey: state.key) == nil else { return }
            let (item, download) = try makeDownload(state, client: client)
            prefetches[state.key] = Prefetch(item: item, download: download)
            download.start()
            Task { await self.streamMotion(state.key, client: client) }
            Diagnostics.log("prefetch \(state.key): sending to iPhone early")
        } catch {
            if !(error is CancellationError) { Diagnostics.log("prefetch failed: \(error.localizedDescription)") }
        }
    }

    /// Plays a prefetched song from its transfer, complete or still arriving.
    private func adopt(_ prefetched: Prefetch, key: String, continuing: Bool, replacing: Track? = nil) {
        Diagnostics.log("play \(key): prefetched, \(prefetched.done == nil ? "still arriving" : "complete")")
        var item = prefetched.item
        if let done = prefetched.done {
            item.received = item.total
            streamed[key] = Streamed(item: item, download: prefetched.download, part: done)
            if item.track.motionURL == nil, let client { Task { await self.streamMotion(key, client: client) } }
        } else {
            item.received = prefetched.download.progress.received
            saving.insert(item, at: 0)
            downloads[key] = prefetched.download
        }
        begin(item.track, continuing: continuing, replacing: replacing)
        prefetchNext()
    }

    /// Cancels prefetched songs other than `key` and discards what arrived.
    private func discardPrefetches(keeping key: String?) {
        prefetchTask?.cancel()
        prefetchTask = nil
        for (other, prefetched) in prefetches where other != key {
            prefetched.download.cancel()
            prefetches[other] = nil
            Library.removeIncomplete(other)
            Diagnostics.log("prefetch \(other): discarded")
        }
    }

    private func progressed(_ key: String, received: Int64, total: Int64) {
        guard let index = saving.firstIndex(where: { $0.track.key == key }) else { return }
        saving[index].received = received
        saving[index].total = total
        player.streamProgressed(key: key)
    }

    private func finished(_ key: String, _ result: Result<URL, Error>) {
        if var prefetched = prefetches[key] {  // the next song, not played yet: keep the file until it is
            switch result {
            case .success(let part):
                prefetched.done = part
                prefetches[key] = prefetched
                Diagnostics.log("prefetch \(key): complete on iPhone, not in the library until played")
            case .failure:
                prefetches[key] = nil
                Library.removeIncomplete(key)
            }
            return
        }
        let download = downloads.removeValue(forKey: key)
        guard let index = saving.firstIndex(where: { $0.track.key == key }) else { return }
        var item = saving.remove(at: index)
        switch result {
        case .success(let part):
            guard let download, item.track.detailsPending || !downloadKeys.contains(key) else {
                save(item, from: part, key: key)
                break
            }
            item.received = item.total
            streamed[key] = Streamed(item: item, download: download, part: part)  // not saved: Download keeps it, once its details are here
            Diagnostics.log("streamed \(key): complete, \(item.total) bytes, not saved")
            if item.track.motionURL == nil, let client { Task { await self.streamMotion(key, client: client) } }
            trimStreamed()
            return self.index()  // the library is as it was
        case .failure(let error):
            var failure = ServerClient.describe(error)
            let downloading = downloadKeys.contains(key)
            failure.message = "“\(item.track.title)” " + (downloading ? "wasn't downloaded. " : "stopped streaming. ") + failure.message
            notice = failure
            if player.isCurrent(item.track) { player.fail(failure.message) }
        }
        Library.removeIncomplete(key)
        reload()
    }

    /// Moves a complete stream into the library with its sidecars, then fetches its animated artwork.
    private func save(_ item: SavingItem, from part: URL, key: String) {
        downloadKeys.remove(key)
        if track(forKey: key) != nil {
            return Diagnostics.log("saved \(key): already in the library, kept the existing copy")
        }
        do {
            let saved = try Library.save(audioAt: part, as: item.track.fileName, info: item.track.info,
                                         syncedLyrics: item.syncedLyrics, artwork: item.artwork)
            Diagnostics.log("saved \(key) as \(saved.lastPathComponent), \(item.total) bytes")
            if let local = item.track.motionURL, let clip = try? Data(contentsOf: local) {
                try? Library.saveMotion(clip, for: saved)
            } else if let client {
                Task { await self.saveMotion(from: "tracks/\(key)/motion", for: saved, client: client) }
            }
        } catch {
            notice = Notice(kind: .error, message: "“\(item.track.title)” couldn't be downloaded to this iPhone.",
                            detail: error.localizedDescription)
        }
    }

    // MARK: Lossless or Dolby Atmos for one song

    /// The switches in a song's menu need the computer, and the link the song came from.
    func canChooseCopy(_ track: Track) -> Bool {
        client != nil && TrackID.key(for: track.info.sourceURL) == track.key && track.key != nil
    }

    /// Sets a song to Lossless or Dolby Atmos, or back to its ordinary copy. The copy here goes on until the
    /// computer has the other one ready: a song playing changes at the same moment with the queue as it was,
    /// and a saved song's file is replaced once the new one has arrived completely.
    func setCopy(_ copy: LosslessPolicy.Copy, for track: Track) {
        guard canChooseCopy(track), let key = track.key, let link = track.info.sourceURL else { return }
        copyTask?.cancel()
        copySwitching = nil
        guard allows(copy) else { return }
        let before = LosslessPolicy.copy(for: key)
        LosslessPolicy.choose(copy, for: key)
        copySwitching = key
        copyTask = Task { await switchCopy(of: key, link: link, to: copy, from: before) }
    }

    /// The Lossless and Dolby Atmos buttons in a song's row: remembers the choice and lets go of another copy that is
    /// already here, so the song can be played as usual. False if there is nothing left to play: the song playing
    /// changes in place, or the network doesn't allow it.
    func ask(for copy: LosslessPolicy.Copy, of result: SearchResult) -> Bool {
        let key = result.key
        guard allows(copy) else { return false }
        if let playing = player.current, playing.key == key, canChooseCopy(playing) {
            if !copy.matches(playing.info.audioQuality) { setCopy(copy, for: playing) }
            if !player.isPlaying { player.togglePlayPause() }
            return false
        }
        if let saved = savedTrack(for: result), saved.isSaved, canChooseCopy(saved) {  // plays as it is until the other copy is here
            if !copy.matches(saved.info.audioQuality) { setCopy(copy, for: saved) }
            return true
        }
        LosslessPolicy.choose(copy, for: key)
        askedCopies.insert(key)
        let here = savingItem(forKey: key) ?? prefetches[key]?.item
        if let here, !copy.matches(here.track.info.audioQuality) {
            SeenQualities.remember(here.track.info.audioQuality, for: key)  // its album keeps that badge
            downloads.removeValue(forKey: key)?.cancel()
            prefetches.removeValue(forKey: key)?.download.cancel()
            saving.removeAll { $0.track.key == key }
            streamed[key] = nil
            Library.removeIncomplete(key)
            reload()
        }
        return true
    }

    /// Says so when Settings doesn't allow this copy on the network in use.
    private func allows(_ copy: LosslessPolicy.Copy) -> Bool {
        let allowed = switch copy {
        case .lossless: LosslessPolicy.allowedNow
        case .atmos: LosslessPolicy.atmosAllowedNow
        case .ordinary: true
        }
        guard !allowed else { return true }
        copyNotice = Notice(kind: .error, message: "\(copy == .atmos ? "Dolby Atmos" : "Lossless") isn't allowed on the network this iPhone is on. Change it in Audio Quality Settings.")
        return false
    }

    /// Says so when the copy asked for with a button wasn't found, and doesn't ask for it again next time.
    private func checkCopy(_ state: PreparedTrack, title: String) {
        guard askedCopies.remove(state.key) != nil, let copy = LosslessPolicy.copy(for: state.key), copy != .ordinary,
              !copy.matches(state.audioQuality) else { return }
        // Lossless that came instead of Dolby Atmos is what this song plays in from now on.
        LosslessPolicy.choose(LosslessPolicy.Copy.lossless.matches(state.audioQuality) ? .lossless : nil, for: state.key)
        let plays = Self.shortName(state.audioQuality)
        copyNotice = Notice(kind: .error, message: copy == .atmos && state.atmosBusy == true
            ? "The Dolby Atmos source for “\(title)” is busy. It plays in \(plays). Try again in a moment."
            : "Your computer found no \(copy.name) copy of “\(title)”. It plays in \(plays).")
    }

    private static func shortName(_ quality: AudioQuality?) -> String {
        quality?.shownBadge ?? AudioQuality.name(quality?.codec) ?? "Opus"
    }

    /// Puts a completely downloaded copy in the place of a saved song's file, in the player and queue too.
    func replaceFile(of track: Track, with file: URL, state: PreparedTrack) throws {
        let audio = try Library.replace(track, with: file, named: state.filename ?? track.fileName, quality: state.audioQuality)
        Diagnostics.log("copy \(state.key): saved file is now \(state.audioQuality?.label ?? "another copy")")
        let wasHere = player.isCurrent(track)
        noteSaved(audio, insteadOf: track)
        guard let new = tracks.first(where: { $0.audioURL == audio }) else { return }
        if wasHere { player.swap(to: new) } else { player.refile(track, as: new) }  // paused: goes on with the new file
    }

    private func switchCopy(of key: String, link: String, to copy: LosslessPolicy.Copy, from before: LosslessPolicy.Copy?) async {
        defer { if !Task.isCancelled { copySwitching = nil } }
        do {
            // The copy playing arrives completely first, so asking for the other one can't cut it short.
            while downloads[key] != nil { try await Task.sleep(for: .milliseconds(300)) }
            guard track(forKey: key) != nil || player.current?.key == key else { return }
            let reached = try await reach { try await $0.resolve(link, patient: copy != .ordinary) }
            var state = reached.answer
            while state.stage != "ready" {
                if state.stage == "failed" {
                    throw ServerError(message: state.error ?? "The computer couldn't prepare this copy.", detail: state.detail, code: state.code)
                }
                state = try await nextStatus(after: state, client: reached.client)
            }
            try Task.checkCancellation()
            guard state.key == key, downloads[key] == nil else { return }
            if let saved = track(forKey: key) {
                if !copy.matches(state.audioQuality) {
                    LosslessPolicy.choose(before, for: key)
                    copyNotice = Notice(kind: .error, message: copy == .atmos && state.atmosBusy == true
                        ? "The Dolby Atmos source for “\(saved.title)” is busy. Try again in a moment."
                        : "Your computer found no \(copy.name) copy of “\(saved.title)”. The song on this iPhone stays as it is.")
                    return
                }
                guard state.audioQuality?.shownBadge != saved.info.audioQuality?.shownBadge else { return }
                guard let size = state.size, size > 0 else { throw ServerError(message: "The computer didn't say how large the audio is.", code: "bad_size") }
                let file = try await reached.client.download(key, size: size)
                defer { try? FileManager.default.removeItem(at: file) }  // does nothing once it was moved
                try Task.checkCancellation()
                if let old = track(forKey: key) { try replaceFile(of: old, with: file, state: state) }  // nil: deleted meanwhile
                return
            }
            guard let playing = player.current, playing.key == key, !playing.isSaved else { return }
            // No Dolby Atmos, but the computer has the song in lossless now: that plays instead of going to waste.
            let instead = copy == .atmos && LosslessPolicy.allowedNow && LosslessPolicy.Copy.lossless.matches(state.audioQuality)
                && playing.info.audioQuality?.losslessBadge == nil
            if !copy.matches(state.audioQuality), !instead {
                LosslessPolicy.choose(before, for: key)
                let keeps = Self.shortName(playing.info.audioQuality)
                copyNotice = Notice(kind: .error, message: copy == .atmos && state.atmosBusy == true
                    ? "The Dolby Atmos source for “\(playing.title)” is busy. It keeps playing in \(keeps). Try again in a moment."
                    : "Your computer found no \(copy.name) copy of “\(playing.title)”. It keeps playing in \(keeps).")
                return
            }
            guard state.audioQuality?.shownBadge != playing.info.audioQuality?.shownBadge else { return }
            let old = savingItem(forKey: key)
            streamed[key] = nil
            let motion = Library.clearCopy(key, keeping: old?.track.motionURL ?? playing.motionURL)
            var track = try beginStream(state, client: reached.client, motion: motion)
            // It is the same song: a cover or lyrics that didn't come with this copy stay as they were.
            let cover = track.artworkURL == nil ? old?.artwork : nil, lyrics = track.lrcURL == nil ? old?.syncedLyrics : nil
            if cover != nil || lyrics != nil {
                try? applyDetails(track.info, synced: lyrics, artwork: cover, to: track, key: key)
                track = savingItem(forKey: key)?.track ?? track
            }
            player.swap(to: track)
            SeenQualities.remember(playing.info.audioQuality, for: key)
            SeenQualities.remember(state.audioQuality, for: key)
            if instead {
                let busy = state.atmosBusy == true, now = Self.shortName(state.audioQuality)
                LosslessPolicy.choose(busy ? before : .lossless, for: key)  // busy: nothing says the song has no Atmos
                copyNotice = Notice(kind: .warning, message: busy
                    ? "The Dolby Atmos source for “\(playing.title)” is busy. It now plays in \(now). Try again in a moment."
                    : "Your computer found no Dolby Atmos copy of “\(playing.title)”. It now plays in \(now).")
            }
            Diagnostics.log("copy \(key): now \(state.audioQuality?.label ?? "another copy")")
        } catch {
            guard !Task.isCancelled else { return }
            LosslessPolicy.choose(before, for: key)  // the copy playing goes on
            copyNotice = ServerClient.describe(error)
        }
    }

    // MARK: Download

    /// Download in the player's menu: saves a streaming song to the library, at once if every byte has
    /// arrived, otherwise as soon as it has. The choice outlasts Try Again after a lost stream.
    func download(_ track: Track) {
        guard canDownload(track), let key = track.key else { return }
        downloadKeys.insert(key)
        if let done = streamed[key], !done.item.track.detailsPending {
            keepStreamed(key)
        } else {
            Diagnostics.log("download \(key): saved once every byte and its details have arrived")
        }
    }

    /// Cancel Download: the song keeps streaming, but isn't saved.
    func cancelDownload(_ key: String?) {
        guard let key else { return }
        downloadKeys.remove(key)
        Diagnostics.log("download \(key): cancelled, still streaming")
    }

    private func keepStreamed(_ key: String) {
        guard let done = streamed.removeValue(forKey: key) else { return }
        save(done.item, from: done.part, key: key)
        Library.removeIncomplete(key)
        reload()
    }

    /// Discards finished streams that weren't downloaded, except the song playing and the last two.
    private func trimStreamed() {
        let playing = player.current?.key
        let old = streamed.filter { $0.key != playing && !downloadKeys.contains($0.key) }.sorted { $0.value.finished > $1.value.finished }.dropFirst(2)
        for (key, _) in old {
            streamed[key] = nil
            Library.removeIncomplete(key)
            Diagnostics.log("streamed \(key): discarded")
        }
    }

    /// Animated artwork for a song that is streaming or was streamed, kept beside its transfer so the player can
    /// show it. Asked for as soon as the stream starts: the computer searches while the audio still arrives, so
    /// the clip is usually there before the song finishes transferring.
    private func streamMotion(_ key: String, client: ServerClient) async {
        guard motionRequests.insert(key).inserted else { return }  // the request already waiting brings it
        defer { motionRequests.remove(key) }
        guard let clip = await client.motion("tracks/\(key)/motion", patience: 120).clip,
              streamed[key] != nil || saving.contains(where: { $0.track.key == key }) || prefetches[key] != nil,
              let folder = try? Library.incompleteFolder(for: key) else { return }
        let url = folder.appending(path: "motion.mp4")
        guard (try? clip.write(to: url, options: .atomic)) != nil else { return }
        if let index = saving.firstIndex(where: { $0.track.key == key }) { saving[index].track.motionURL = url }
        streamed[key]?.item.track.motionURL = url
        prefetches[key]?.item.track.motionURL = url
        Diagnostics.log("motion \(key): ready for the player")
        self.index()
    }

    /// Stops a download. The song playing keeps streaming; any other transfer stops and what arrived is discarded.
    func cancelSaving(_ item: SavingItem) {
        guard let key = item.track.key else { return }
        if player.isCurrent(item.track) { return cancelDownload(key) }
        downloadKeys.remove(key)
        downloads[key]?.cancel()
        downloads[key] = nil
        saving.removeAll { $0.track.key == key }
        if player.isCurrent(item.track) { player.stop() }
        Library.removeIncomplete(key)
        reload()
    }

    /// Deletes a saved track, its sidecars and its favorite mark.
    func delete(_ track: Track) {
        if let item = saving.first(where: { $0.id == track.id }) { return cancelSaving(item) }
        if player.isCurrent(track) { player.stop() }
        let defaults = UserDefaults.standard
        let favorites = defaults.string(forKey: Favorites.key) ?? ""
        if Favorites.contains(track, in: favorites) {
            defaults.set(Favorites.toggled(track, in: favorites), forKey: Favorites.key)
        }
        playlists.songDeleted(track)
        SeenQualities.forget(track.key)
        Library.delete(track)
        reload()
    }

    // MARK: Download All

    /// Saves songs from the computer one after another without playing them. A song being played goes first.
    func saveAll(_ results: [SearchResult], title: String) {
        guard bulk == nil, client != nil else { return }
        let todo = results.filter { savedTrack(for: $0) == nil }
        guard !todo.isEmpty else {
            notice = Notice(kind: .success, message: "Everything in “\(title)” is already on this iPhone.")
            return
        }
        bulk = BulkSave(title: title, total: todo.count)
        bulkTask = Task { [weak self] in
            for result in todo {
                guard let self, !Task.isCancelled else { break }
                await self.saveOne(result)
                if Task.isCancelled { break }
                self.bulk?.done += 1
            }
            self?.finishBulk()
        }
    }

    func cancelBulk() {
        bulkTask?.cancel()
        if let key = bulkKey, let item = savingItem(forKey: key) { cancelSaving(item) }
    }

    private func finishBulk() {
        guard let done = bulk else { return }
        bulk = nil
        bulkTask = nil
        bulkKey = nil
        let saved = done.done - done.failed
        notice = Notice(kind: done.failed == 0 ? .success : .warning,
                        message: done.failed == 0 ? "Saved \(saved) songs from “\(done.title)”."
                            : "Saved \(saved) of \(done.total) songs from “\(done.title)”.")
    }

    private func saveOne(_ result: SearchResult) async {
        do {
            while request != nil { try await Task.sleep(for: .milliseconds(500)) }
            let reached = try await reach { try await $0.resolve(result.url, prefetch: true) }
            var state = reached.answer
            guard TrackID.isValid(state.key) else { throw ServerError(message: "The computer answered with an unexpected track ID.", code: "bad_key") }
            while state.stage != "ready" {
                if state.stage == "failed" {
                    throw ServerError(message: state.error ?? "The computer couldn't prepare this track.", detail: state.detail, code: state.code)
                }
                try Task.checkCancellation()
                state = try await nextStatus(after: state, client: reached.client)
            }
            guard track(forKey: state.key) == nil else { return }
            if let done = streamed[state.key] {  // streamed a moment ago: save that copy
                downloadKeys.insert(state.key)
                if !done.item.track.detailsPending { keepStreamed(state.key) }
                return
            }
            state = await reached.client.withDetails(state)
            guard savingItem(forKey: state.key) == nil else { return }
            downloadKeys.insert(state.key)
            if let early = prefetches.removeValue(forKey: state.key) {  // sent early as the next song: start over, once
                early.download.cancel()
                Library.removeIncomplete(state.key)
            }
            bulkKey = state.key
            _ = try beginStream(state, client: reached.client)
            while downloads[state.key] != nil { try await Task.sleep(for: .milliseconds(500)) }
            bulkKey = nil
            if track(forKey: state.key) == nil { bulk?.failed += 1 }
        } catch {
            bulkKey = nil
            if !(error is CancellationError), (error as? URLError)?.code != .cancelled {
                bulk?.failed += 1
                Diagnostics.log("save all: \(result.displayTitle): \(error.localizedDescription)")
            }
        }
    }

    /// Songs whose partial files can't be cleared: playing now, or still arriving.
    var keysInUse: Set<String> {
        var keys = Set(downloads.keys).union(prefetches.keys)
        if let playing = player.current?.key { keys.insert(playing) }
        return keys
    }

    /// Deletes every partial file and every finished stream that wasn't downloaded, except the song playing now
    /// and any transfer still arriving.
    func clearIncomplete() {
        let inUse = keysInUse
        for key in streamed.keys where !inUse.contains(key) { streamed[key] = nil }
        Library.clearIncomplete(keeping: inUse)
        reload()
        Diagnostics.log("cleared incomplete downloads")
    }

    // MARK: Connection test

    /// Settings' restart button. The computer's own words come back once its server answers again.
    func restartServer() async {
        guard !isRestarting else { return }
        guard client != nil else {
            restartNotice = Notice(kind: .error, message: "Enter your computer's address first.")
            return
        }
        isRestarting = true
        showRestart(nil, fading: false)
        defer { isRestarting = false }
        do {
            let reached = try await reach { try await $0.restart() }
            let before = reached.answer
            Diagnostics.log("restart: asked for")
            let started = Date()
            while Date().timeIntervalSince(started) < 90 {
                try? await Task.sleep(for: .milliseconds(700))
                guard let info = try? await reached.client.health(), let now = info["instance"] as? String, now != before else { continue }
                let told = (info["restarted"] as? [String: Any])?["message"] as? String
                Diagnostics.log("restart: back after \(Int(Date().timeIntervalSince(started))) s")
                showRestart(true, fading: true)
                UIAccessibility.post(notification: .announcement, argument: told ?? "GlassRip on your computer is running again.")
                return
            }
            restartNotice = Notice(kind: .error, message: "GlassRip on your computer didn't answer again within 90 seconds. Look at its window there.")
        } catch {
            let problem = ServerClient.describe(error)
            restartNotice = problem.message.contains("too old") || (error as? ServerError)?.code == "server_outdated"
                ? Notice(kind: .error, message: "GlassRip on your computer is too old to restart from here. Update it, then try again.")
                : problem
        }
    }

    func checkServer() async {
        isChecking = true
        defer { isChecking = false }
        await route.refresh()
        guard let client else {
            connectionNotice = Notice(kind: .error, message: "Enter the address your computer's server shows, such as http://192.168.1.20:8000.")
            return
        }
        do {
            let info = try await client.health()
            var missing: [String] = []
            if info["yt_dlp"] as? String == nil { missing.append("yt-dlp") }
            if info["spotdl"] as? String == nil { missing.append("SpotDL") }
            if info["ffmpeg"] as? Bool != true { missing.append("FFmpeg") }
            if (info["js_runtimes"] as? [String])?.isEmpty == true { missing.append("Deno or Node.js") }
            let found: [String?] = [
                (info["server"] as? String).map { "server \($0)" },
                (info["yt_dlp"] as? String).map { "yt-dlp \($0)" },
                (info["spotdl"] as? String).map { "SpotDL \($0)" },
                (info["ffmpeg_version"] as? String).map { "FFmpeg \($0)" },
                (info["js_runtimes"] as? [String]).flatMap { $0.isEmpty ? nil : "JS: " + $0.joined(separator: ", ") },
            ]
            let details = found.compactMap { $0 }.joined(separator: " · ")
            let features = info["features"] as? [String] ?? []
            losslessCodecs = (info["losslessCodecs"] as? [String]) ?? ["alac"]
            if !features.contains("stream") {
                connectionNotice = Notice(kind: .warning, message: "Connected, but this server is too old to stream. Update it on your computer as the README describes.",
                                          detail: details)
            } else if missing.isEmpty {
                let online = await onlineResult()
                connectionNotice = Notice(kind: .success, message: "Connected to the computer." + online, detail: details)
            } else {
                connectionNotice = Notice(kind: .warning, message: "Connected, but the computer is missing: \(missing.joined(separator: ", ")).",
                                          detail: details)
            }
        } catch {
            connectionNotice = ServerClient.describe(error)
        }
    }

    /// The second half of the connection test: whether the address for use away from home answers too.
    private func onlineResult() async -> String {
        guard let online = route.online else {
            return ServerClient.missingAwayKey ? " Away from home won't work yet: the key is missing. Scan the code in Away from Home on your computer again." : ""
        }
        if route.client?.base == online.base { return " Using the online address." }
        do {
            _ = try await online.health()
            return " The online address works too."
        } catch {
            return " The online address doesn't answer yet: \(ServerClient.describe(error).message)"
        }
    }

    // MARK: Song details

    func dismissUpdateNotice() {
        updateNotice = nil
    }

    /// Saves the album's animated artwork beside a track once the computer has found it. Never fails.
    /// Saves the animated artwork, if any. Only once the server has given a definite answer is the song
    /// marked as checked, so a dropped connection doesn't make Update Songs Missing Details skip it for a week.
    func saveMotion(from path: String, for audio: URL, client: ServerClient) async {
        let answer = await client.motion(path)
        if let clip = answer.clip { try? Library.saveMotion(clip, for: audio) }
        if answer.definite { try? Library.markDetailsChecked(audio) }
        reload()
    }

    /// Update Details for a song that is only streaming: titles, lyrics, artwork and animated artwork from the
    /// computer again. They are kept beside the stream, so the player shows them now and Download keeps them.
    func updateStreamDetails(of track: Track) async {
        guard updateProgress == nil, let key = track.key, savingItem(forKey: key) != nil else { return }
        guard let client = await route.settled() else {
            updateNotice = Notice(kind: .error, message: "Set your computer's address first.")
            return
        }
        updateNotice = nil
        updateProgress = "Updating…"
        defer { updateProgress = nil }
        do {
            let jobID = UUID().uuidString
            let duration = track.info.duration ?? (player.isCurrent(track) && player.duration > 0 ? player.duration : nil)
            let job = try await client.refresh(track, duration: duration, jobID: jobID)
            guard savingItem(forKey: key) != nil else { return }  // the stream ended meanwhile: nothing to keep
            let folder = try Library.incompleteFolder(for: key)
            try applyDetails(job.info, synced: job.lyrics?.synced, artwork: job.artworkFile, to: track, key: key)
            // Animated artwork: Apple Music's, else a Spotify canvas, as the computer finds it for a refresh.
            if let clip = await client.motion("jobs/\(jobID)/motion").clip, savingItem(forKey: key) != nil {
                let url = folder.appending(path: "motion-\(UUID().uuidString.prefix(8)).mp4")
                try clip.write(to: url, options: .atomic)
                let oldMotion = savingItem(forKey: key)?.track.motionURL
                changeStream(key) { $0.track.motionURL = url }
                if let oldMotion, oldMotion.deletingLastPathComponent() == folder { try? FileManager.default.removeItem(at: oldMotion) }
                index()
            }
            updateNotice = Notice(kind: .success, message: "Updated the song's details.")
        } catch {
            updateNotice = ServerClient.describe(error)
        }
    }

    /// Three taps on the source under the lyrics: this song takes the next source's synced lyrics and keeps to
    /// it. After the last one it starts over with the first. Returns what to say when nothing changed.
    func switchLyrics(of track: Track) async -> String? {
        guard let current = track.info.syncedLyricsSource else { return "These lyrics don't name a source." }
        guard let client = await route.settled() else { return "Set your computer's address first." }
        do {
            let duration = track.info.duration ?? (player.isCurrent(track) && player.duration > 0 ? player.duration : nil)
            var skipped = (track.info.skippedLyrics ?? []) + [current]
            var found = try await client.lyrics(for: track, duration: duration, skipping: skipped)
            if (found.synced ?? "").isEmpty {  // no source is left
                skipped = []
                found = try await client.lyrics(for: track, duration: duration, skipping: skipped)
            }
            guard let synced = found.synced, found.syncedSource != current, LRCParser.fits(synced, duration: duration) else {
                return "No other source has synced lyrics for this song."
            }
            if let key = track.key, savingItem(forKey: key) != nil {  // still streaming: kept beside the stream
                let url = try Library.incompleteFolder(for: key).appending(path: "lyrics.lrc")
                try Data(synced.utf8).write(to: url, options: .atomic)
                changeStream(key) { item in
                    item.track.info = item.track.info.with(found, skipped: skipped)
                    item.track.lrcURL = url
                    item.syncedLyrics = synced
                }
                index()
            } else {
                try Library.switchLyrics(track.audioURL, to: found, skipped: skipped)
                reload()
            }
            return nil
        } catch let error as ServerError where error.code == "not_found" {
            return "Restart GlassRip on your computer to use this."
        } catch {
            return ServerClient.describe(error).message
        }
    }

    /// Gives a streaming song new details, lyrics and artwork, and shows them.
    private func applyDetails(_ new: TrackInfo, synced: String?, artwork: (data: Data, ext: String)?, to track: Track, key: String) throws {
        let folder = try Library.incompleteFolder(for: key)
        let old = track.info
        var info = Library.merged(old, with: new)
        var lyrics: (url: URL, text: String)?
        if let synced, !synced.isEmpty, LRCParser.fits(synced, duration: info.duration),
           !(old.wordSync == true && info.wordSync != true && track.lrcURL != nil) {
            let url = folder.appending(path: "lyrics.lrc")
            try Data(synced.utf8).write(to: url, options: .atomic)
            lyrics = (url, synced)
        } else {
            info.syncedLyricsSource = old.syncedLyricsSource
            info.translations = old.translations ?? info.translations
            info.wordSync = old.wordSync ?? info.wordSync
        }
        var cover: URL?
        if let artwork {  // a new name, so no cached picture of the old file is shown
            let url = folder.appending(path: "artwork-\(UUID().uuidString.prefix(8)).\(artwork.ext)")
            try artwork.data.write(to: url, options: .atomic)
            cover = url
        }
        let oldCover = track.artworkURL
        changeStream(key) { item in
            item.track.info = info
            if let lyrics {
                item.track.lrcURL = lyrics.url
                item.syncedLyrics = lyrics.text
            }
            if let cover {
                item.track.artworkURL = cover
                item.artwork = artwork
            }
        }
        if cover != nil, let oldCover, oldCover.deletingLastPathComponent() == folder {
            try? FileManager.default.removeItem(at: oldCover)
        }
        index()
    }

    /// Changes a streaming song wherever it is kept: arriving, finished, or sent ahead for the queue.
    private func changeStream(_ key: String, _ change: (inout SavingItem) -> Void) {
        if let index = saving.firstIndex(where: { $0.track.key == key }) { change(&saving[index]) }
        if streamed[key] != nil { change(&streamed[key]!.item) }
        if prefetches[key] != nil { change(&prefetches[key]!.item) }
    }

    /// Looks up Spotify titles, lyrics and artwork again for tracks that are already on the iPhone.
    /// With `onlyMissing`, songs that already have everything, or were looked up in the last week, are skipped.
    func updateDetails(of tracks: [Track], onlyMissing: Bool = false) async {
        guard updateProgress == nil else { return }
        guard let client = await route.settled() else {
            updateNotice = Notice(kind: .error, message: "Set your computer's address first.")
            return
        }
        let saved = tracks.filter(\.isSaved)
        let selection = onlyMissing ? saved.filter(\.needsDetails) : saved
        let skipped = saved.count - selection.count
        guard !selection.isEmpty else {
            updateNotice = Notice(kind: .success, message: saved.isEmpty ? "No saved songs to update."
                                  : "All \(saved.count) songs are up to date. Nothing to look up.")
            return
        }
        updateNotice = nil
        defer { updateProgress = nil }
        var artworkSearch: Task<Void, Never>?  // the previous song's animated artwork, while the next one is looked up
        for (index, track) in selection.enumerated() {
            updateProgress = selection.count == 1 ? "Updating…" : "Updating \(index + 1) of \(selection.count)…"
            do {
                var duration = track.info.duration
                if duration == nil { duration = await Library.duration(of: track.audioURL) }
                let jobID = UUID().uuidString
                let job = try await client.refresh(track, duration: duration, jobID: jobID)
                try Library.update(track, with: job.info, syncedLyrics: job.lyrics?.synced, artwork: job.artworkFile)
                ArtworkView.forget(track.audioURL)
                reload()
                await artworkSearch?.value
                artworkSearch = Task { await self.saveMotion(from: "jobs/\(jobID)/motion", for: track.audioURL, client: client) }
            } catch {
                await artworkSearch?.value
                updateNotice = ServerClient.describe(error)
                return
            }
        }
        await artworkSearch?.value
        let done = selection.count == 1 ? "Updated 1 song." : "Updated \(selection.count) songs."
        updateNotice = Notice(kind: .success, message: tracks.count == 1 ? "Updated the song's details."
                              : skipped > 0 ? done + " Skipped \(skipped) that were already up to date." : done)
    }
}
