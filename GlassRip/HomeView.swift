import SwiftUI

/// What Home and Library ask the rest of the app for.
struct TabActions {
    let openPlayer: (NowPlayingView.Panel) -> Void
    let openSettings: () -> Void
    let showSearch: () -> Void
    let showLibrary: () -> Void
    let updateDetails: (Track) -> Void
}

/// Covers with their colours, made once and kept while there is room.
@MainActor
enum CoverStills {
    private final class Box { let still: MeltingStill; init(_ still: MeltingStill) { self.still = still } }
    private static let cache = NSCache<NSURL, Box>()

    static func still(_ url: URL) async -> MeltingStill? {
        if let hit = cached(url) { return hit }
        guard let image = await Task.detached(priority: .userInitiated, operation: { ArtworkView.read(url, pixels: 1400) }).value else { return nil }
        let still = await MeltingStill.make(image)
        cache.setObject(Box(still), forKey: url as NSURL)
        return still
    }

    static func cached(_ url: URL) -> MeltingStill? { cache.object(forKey: url as NSURL)?.still }
}

/// A tall card: a cover whose colours run on below it, with the title over them.
struct CanvasCard: View {
    let kicker: String
    let title: String
    let subtitle: String?
    let cover: URL?
    var width: CGFloat = 264
    @State private var still: MeltingStill?
    @ScaledMetric(relativeTo: .headline) private var words: CGFloat = 92

    var body: some View {
        let still = still ?? cover.flatMap { CoverStills.cached($0) }
        ZStack(alignment: .bottom) {
            MeltingArt(still: still)
            VStack(spacing: 2) {
                Text(kicker)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.ink.opacity(0.75))
                Text(title)
                    .font(.headline)
                    .foregroundStyle(.ink)
                    .rowLineLimit(1)
                if let subtitle {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.ink.opacity(0.8))
                        .rowLineLimit(1)
                }
            }
            .multilineTextAlignment(.center)
            .padding(.horizontal, 14)
            .frame(width: width, height: words)
        }
        .frame(width: width, height: width + words)
        .clipShape(.rect(cornerRadius: 20))
        .overlay { RoundedRectangle(cornerRadius: 20).strokeBorder(.white.opacity(0.12), lineWidth: 0.5) }
        .environment(\.colorScheme, still?.isLight == true ? .light : .dark)
        .contentShape(.rect(cornerRadius: 20))
        .accessibilityElement(children: .combine)
        .task(id: cover) { if let cover { self.still = await CoverStills.still(cover) } }
    }
}

/// Home: what to go on with, what was played last, songs like those, and what is new on this iPhone.
struct HomeView: View {
    let model: AppModel
    @Binding var path: [MusicPage]
    let actions: TabActions
    @State private var similar: [SearchResult] = []
    /// The song the similar ones belong to.
    @State private var similarTo: RecentSong?

    private var isEmpty: Bool { model.tracks.isEmpty && model.playlists.all.isEmpty && model.recents.songs.isEmpty }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    LibraryStatus(model: model, openPlayer: actions.openPlayer)
                    if isEmpty { welcome } else { shelves }
                }
                .padding(.bottom, 24)
            }
            #if DEBUG
            .defaultScrollAnchor(UserDefaults.standard.bool(forKey: "previewScrollEnd") ? .bottom : .top)
            #endif
            .navigationTitle("Home")
            .navigationDestination(for: MusicPage.self) { MusicPageView(model: model, page: $0) }
            .libraryChrome(openSettings: actions.openSettings, reload: model.reload)
            .animation(.smooth, value: model.saving.map(\.id))
            .task(id: model.recents.songs.first?.id) { await findSimilar() }
        }
    }

    private var welcome: some View {
        ContentUnavailableView {
            Label("Your music starts here", systemImage: "music.note.house")
        } description: {
            Text("Search for a song and play it, or bring your playlists over from Spotify.")
        } actions: {
            Button("Import Playlist") { model.playlists.importing = .choose }
                .buttonStyle(.glassProminent)
            Button("Search", action: actions.showSearch)
                .buttonStyle(.glass)
        }
        .padding(.top, 60)
    }

    @ViewBuilder
    private var shelves: some View {
        let albums = model.savedAlbums
        if !model.playlists.all.isEmpty || !albums.isEmpty {
            Shelf(title: "Top Picks", open: nil) {
                ForEach(model.playlists.all.prefix(6)) { playlist in
                    NavigationLink(value: MusicPage.saved(playlist.id)) {
                        CanvasCard(kicker: "Playlist", title: playlist.name, subtitle: plural(playlist.songs.count, "song"),
                                   cover: model.playlists.coverURL(of: playlist))
                    }
                    .buttonStyle(.plain)
                }
                ForEach(albums.prefix(max(2, 8 - model.playlists.all.count))) { album in
                    if let page = MusicPage.albumPage(of: album) {
                        NavigationLink(value: page) {
                            CanvasCard(kicker: "Album", title: album.album ?? "", subtitle: album.info.albumArtist ?? album.info.artists?.first,
                                       cover: album.artworkURL)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        if !model.recents.songs.isEmpty {
            Shelf(title: "Recently Played", open: nil) {
                ForEach(model.recents.songs.prefix(15)) { recentTile($0) }
            }
        }
        if let similarTo, !similar.isEmpty {
            Shelf(title: "More Like “\(similarTo.result.displayTitle)”", open: nil) {
                ForEach(similar.prefix(15)) { result in
                    Button { model.play(result, in: similar) } label: {
                        AlbumTile(title: result.displayTitle, subtitle: result.artistText, path: result.artwork, localArtwork: nil, client: model.client)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Plays this song")
                    .contextMenu { resultMenu(result) { model.play(result, in: similar) } }
                }
            }
        }
        if !model.tracks.isEmpty {
            Shelf(title: "Recently Added", open: { path.append(.shelf(.songs)) }) {
                ForEach(model.tracks.prefix(12)) { SongTile(model: model, track: $0, actions: actions) }
            }
        }
        if !albums.isEmpty {
            Shelf(title: "Albums", open: { path.append(.shelf(.albums)) }) {
                ForEach(albums.prefix(12)) { AlbumLink(model: model, track: $0) }
            }
        }
        let artists = model.savedArtists
        if !artists.isEmpty {
            Shelf(title: "Artists", open: { path.append(.shelf(.artists)) }) {
                ForEach(artists.prefix(12)) { artist in
                    NavigationLink(value: artist.page) {
                        VStack(spacing: 6) {
                            ArtworkView(url: artist.cover, size: 112, cornerRadius: 56)
                            Text(artist.name).font(.subheadline).rowLineLimit(1)
                        }
                        .frame(width: 112)
                        .accessibilityElement(children: .combine)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func recentTile(_ song: RecentSong) -> some View {
        let saved = model.recentTrack(song)
        let play = {
            if let saved { model.play(saved, in: [saved]) } else if !song.result.url.isEmpty { model.play(song.result) }
        }
        return Button {
            if let saved, model.player.isCurrent(saved) { actions.openPlayer(.artwork) } else { play() }
        } label: {
            AlbumTile(title: song.result.displayTitle, subtitle: song.result.artistText, path: song.result.artwork,
                      localArtwork: saved?.artworkURL ?? model.recents.coverURL(of: song), client: model.client, prefersLocal: true)
        }
        .buttonStyle(.plain)
        .accessibilityHint("Plays this song")
        .contextMenu { resultMenu(song.result, play: play) }
    }

    @ViewBuilder
    private func resultMenu(_ result: SearchResult, play: @escaping () -> Void) -> some View {
        Button("Play", systemImage: "play", action: play)
        if !result.url.isEmpty {
            Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") { model.enqueue(.result(result), next: true) }
            Button("Add to Queue", systemImage: "text.line.last.and.arrowtriangle.forward") { model.enqueue(.result(result), next: false) }
            AddToPlaylistMenu(model: model, songs: [PlaylistSong(result)])
            GoToButtons(album: MusicPage.albumPage(of: result), artists: MusicPage.artistPages(of: result)) { path.append($0) }
        }
    }

    /// Songs like the one played last, from the computer. Keeps the old ones when it can't be asked.
    private func findSimilar() async {
        guard let song = model.recents.songs.first, similarTo?.id != song.id,
              (try? await Task.sleep(for: .seconds(1.5))) != nil,  // the song itself goes first
              let found = try? await model.reach({ try await $0.radio(like: song.result) }).answer,
              !Task.isCancelled, !found.isEmpty else { return }
        withAnimation(.smooth) {
            similar = found
            similarTo = song
        }
    }
}

/// The result of "Update Details" and the songs being downloaded from the player, over Home and Library.
struct LibraryStatus: View {
    let model: AppModel
    let openPlayer: (NowPlayingView.Panel) -> Void

    var body: some View {
        let downloading = model.saving.filter { model.downloadKeys.contains($0.track.key ?? "") }
        Group {
            if let progress = model.updateProgress {
                Label { Text(progress) } icon: { ProgressView() }
            } else if let notice = model.updateNotice {
                HStack(alignment: .top) {
                    NoticeView(notice: notice)
                    Spacer(minLength: 0)
                    Button("Dismiss", systemImage: "xmark", action: model.dismissUpdateNotice)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .frame(width: 44, height: 44)
                }
            }
            if let notice = model.notice { NoticeView(notice: notice).task(id: notice) { await clear(notice) } }
            ForEach(downloading) { item in
                SavingRow(item: item, isCurrent: model.player.isCurrent(item.track)) {
                    if model.player.isCurrent(item.track) { openPlayer(.artwork) } else { model.play(item.track, in: [item.track]) }
                }
                .contextMenu { Button("Cancel Download", systemImage: "xmark", role: .destructive) { model.cancelSaving(item) } }
            }
        }
        .padding(.horizontal, 20)
    }

    private func clear(_ notice: Notice) async {
        guard notice.kind == .success else { return }
        try? await Task.sleep(for: .seconds(3))
        if model.notice == notice { model.showNotice(nil) }
    }
}

struct SongTile: View {
    let model: AppModel
    let track: Track
    let actions: TabActions
    var size: CGFloat? = 160

    var body: some View {
        let play = { model.play(track, in: model.tracks) }
        Button {
            if model.player.isCurrent(track) { actions.openPlayer(.artwork) } else { play() }
        } label: {
            AlbumTile(title: track.title, subtitle: track.artist, path: nil, localArtwork: track.artworkURL, client: model.client, size: size)
        }
        .buttonStyle(.plain)
        .accessibilityHint(model.player.isCurrent(track) ? "Opens the player" : "Plays this song")
        .contextMenu {
            SongMenu(model: model, track: track, play: play, openPlayer: actions.openPlayer, updateDetails: actions.updateDetails)
        }
    }
}

/// A saved album's cover and name. `track` is one of its songs.
struct AlbumLink: View {
    let model: AppModel
    let track: Track
    var size: CGFloat? = 160

    var body: some View {
        if let page = MusicPage.albumPage(of: track) {
            NavigationLink(value: page) {
                AlbumTile(title: track.album ?? "", subtitle: track.info.albumArtist ?? track.info.artists?.first,
                          path: nil, localArtwork: track.artworkURL, client: model.client, size: size)
            }
            .buttonStyle(.plain)
        }
    }
}

/// An artist of saved songs, with the cover of the newest one.
struct SavedArtist: Identifiable {
    let name: String
    let cover: URL?
    let song: String
    var count: Int
    var id: String { Names.plain(name) }
    var page: MusicPage { .artist(name: name, id: nil, song: song) }
}

extension AppModel {
    /// The newest saved song of each album.
    var savedAlbums: [Track] {
        var seen = Set<String>()
        return tracks.filter { track in
            guard let album = track.album, !album.isEmpty else { return false }
            let artist = track.info.albumArtist ?? track.info.artists?.first ?? ""
            return seen.insert((album + "\n" + artist).lowercased()).inserted
        }
    }

    /// The artists of the saved songs, those with the most songs first.
    var savedArtists: [SavedArtist] {
        var order: [String] = [], found: [String: SavedArtist] = [:]
        for track in tracks {
            guard let name = track.info.artists?.first ?? track.artist, !name.isEmpty else { continue }
            let key = Names.plain(name)
            if found[key] == nil {
                order.append(key)
                found[key] = SavedArtist(name: name, cover: track.artworkURL, song: track.title, count: 0)
            }
            found[key]?.count += 1
        }
        return order.compactMap { found[$0] }.enumerated().sorted { ($0.element.count, $1.offset) > ($1.element.count, $0.offset) }.map(\.element)
    }

    func recentTrack(_ song: RecentSong) -> Track? {
        savedTrack(for: song.result) ?? song.file.flatMap { file in tracks.first { $0.fileName == file } }
    }
}
