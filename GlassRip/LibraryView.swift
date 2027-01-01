import SwiftUI

/// The lists at the top of the Library.
enum LibraryShelf: String, CaseIterable, Identifiable {
    case playlists = "Playlists", artists = "Artists", albums = "Albums", songs = "Songs", favorites = "Favorites"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .playlists: "music.note.list"
        case .artists: "music.microphone"
        case .albums: "square.stack"
        case .songs: "music.note"
        case .favorites: "star"
        }
    }
}

/// Library, as in Apple Music: its lists, then what was added last. Searching looks through everything saved.
struct LibraryView: View {
    let model: AppModel
    @Binding var path: [MusicPage]
    let actions: TabActions
    @State private var search = ""
    @AppStorage(Favorites.key) private var favorites = ""

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if search.trimmingCharacters(in: .whitespaces).isEmpty {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) { overview }.padding(.bottom, 24)
                    }
                } else {
                    List { results }.listStyle(.plain)
                }
            }
            .navigationTitle("Library")
            .navigationDestination(for: MusicPage.self) { MusicPageView(model: model, page: $0) }
            .searchable(text: $search, prompt: "Search library")
            .libraryChrome(openSettings: actions.openSettings, reload: model.reload)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { NewPlaylistMenu(model: model) }
            }
        }
        .environment(\.tabActions, actions)
    }

    @ViewBuilder
    private var overview: some View {
        LibraryStatus(model: model, openPlayer: actions.openPlayer)
        ForEach(LibraryShelf.allCases) { shelf in
            NavigationLink(value: MusicPage.shelf(shelf)) {
                HStack(spacing: 14) {
                    Image(systemName: shelf.symbol)
                        .foregroundStyle(.tint)
                        .frame(width: 30)
                        .accessibilityHidden(true)
                    Text(shelf.rawValue)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                .font(.title3)
                .frame(minHeight: 48)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 20)
            Divider().padding(.leading, 64)
        }
        if model.tracks.isEmpty, model.playlists.all.isEmpty {
            ContentUnavailableView {
                Label("Nothing saved yet", systemImage: "music.note.list")
            } description: {
                Text("Import a playlist, or play a song and choose Download in the player's ··· menu. Downloaded songs play even when your computer is off.")
            } actions: {
                Button("Import Playlist") { model.playlists.importing = .choose }.buttonStyle(.glassProminent)
                Button("Search", action: actions.showSearch).buttonStyle(.glass)
            }
            .padding(.top, 40)
        } else {
            Text("Recently Added")
                .font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 20)
                .padding(.top, 22)
                .padding(.bottom, 10)
            LibraryGrid {
                ForEach(newest) { item in
                    switch item {
                    case .playlist(let playlist): PlaylistLink(model: model, playlist: playlist)
                    case .album(let track): AlbumLink(model: model, track: track, size: nil)
                    case .song(let track): SongTile(model: model, track: track, actions: actions, size: nil)
                    }
                }
            }
            .padding(.horizontal, 20)
        }
    }

    private enum Item: Identifiable {
        case playlist(Playlist), album(Track), song(Track)
        var id: String {
            switch self {
            case .playlist(let playlist): playlist.id.uuidString
            case .album(let track): "album-" + track.id
            case .song(let track): track.id
            }
        }
    }

    /// Playlists and albums, newest first. Songs without an album stand for themselves.
    private var newest: [Item] {
        let playlists = model.playlists.all.map { (Item.playlist($0), $0.created) }
        let albums = model.savedAlbums.map { (Item.album($0), $0.info.dateAdded ?? .distantPast) }
        let loose = model.tracks.filter { ($0.album ?? "").isEmpty }.map { (Item.song($0), $0.info.dateAdded ?? .distantPast) }
        return (playlists + albums + loose).enumerated()
            .sorted { ($0.element.1, $1.offset) > ($1.element.1, $0.offset) }.prefix(40).map(\.element.0)
    }

    @ViewBuilder
    private var results: some View {
        let text = search.trimmingCharacters(in: .whitespaces)
        let playlists = model.playlists.all.filter { $0.name.localizedStandardContains(text) }
        let songs = model.tracks.filter { track in
            [track.title, track.artist ?? "", track.album ?? ""].contains { $0.localizedStandardContains(text) }
        }
        if !playlists.isEmpty {
            Section("Playlists") {
                ForEach(playlists) { PlaylistRow(model: model, playlist: $0) }
            }
        }
        if !songs.isEmpty || playlists.isEmpty {
            LibrarySection(model: model, tracks: songs, isSearching: true, favorites: favorites, openPlayer: actions.openPlayer,
                           showSearch: actions.showSearch, updateDetails: actions.updateDetails)
        }
    }
}

/// Two covers side by side, more on a wider screen.
struct LibraryGrid<Tiles: View>: View {
    @ViewBuilder let tiles: () -> Tiles

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150, maximum: 240), spacing: 14, alignment: .top)], spacing: 18, content: tiles)
    }
}

struct NewPlaylistMenu: View {
    let model: AppModel

    var body: some View {
        Menu("Add", systemImage: "plus") {
            Button("New Playlist…", systemImage: "music.note.list") { model.playlists.naming = [] }
            Button("Import Playlist…", systemImage: "square.and.arrow.down") { model.playlists.importing = .choose }
        }
        .tint(.primary)
    }
}

/// A playlist's cover and name in a grid.
struct PlaylistLink: View {
    let model: AppModel
    let playlist: Playlist

    var body: some View {
        NavigationLink(value: MusicPage.saved(playlist.id)) {
            AlbumTile(title: playlist.name, subtitle: "Playlist", path: nil, localArtwork: model.playlists.coverURL(of: playlist),
                      client: model.client, size: nil)
        }
        .buttonStyle(.plain)
    }
}

struct PlaylistRow: View {
    let model: AppModel
    let playlist: Playlist

    var body: some View {
        let progress = model.playlists.progress(of: playlist)
        NavigationLink(value: MusicPage.saved(playlist.id)) {
            HStack(spacing: 14) {
                ArtworkView(url: model.playlists.coverURL(of: playlist), size: 64, cornerRadius: 8)
                VStack(alignment: .leading, spacing: 2) {
                    Text(playlist.name).rowLineLimit(1)
                    Text(plural(playlist.songs.count, "song") + (progress.saved < progress.songs ? " · \(progress.saved) downloaded" : ""))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if progress.saved > 0, progress.saved == progress.songs {
                    Image(systemName: "arrow.down.circle.fill").font(.footnote).foregroundStyle(.secondary).accessibilityLabel("Downloaded")
                }
            }
        }
    }
}

/// One of the Library's lists.
struct LibraryShelfView: View {
    let model: AppModel
    let shelf: LibraryShelf
    @Environment(\.tabActions) private var actions
    @State private var order = SongOrder.added
    @State private var deleting: Playlist?
    @AppStorage(Favorites.key) private var favorites = ""

    private enum SongOrder: String, CaseIterable, Identifiable {
        case added = "Recently Added", title = "Title", artist = "Artist"
        var id: String { rawValue }
    }

    var body: some View {
        Group {
            switch shelf {
            case .playlists: playlists
            case .artists: artists
            case .albums: albums
            case .songs: songs(model.tracks)
            case .favorites: songs(model.tracks.filter { Favorites.contains($0, in: favorites) })
            }
        }
        .navigationTitle(shelf.rawValue)
        .tint(.blue)
        .safeAreaInset(edge: .bottom) { PageToast(model: model) }
    }

    private var playlists: some View {
        List {
            ForEach(model.playlists.all) { playlist in
                PlaylistRow(model: model, playlist: playlist)
                    .swipeActions(edge: .trailing) {
                        Button("Delete", systemImage: "trash") { deleting = playlist }.tint(.red)
                    }
            }
        }
        .listStyle(.plain)
        .overlay {
            if model.playlists.all.isEmpty {
                ContentUnavailableView {
                    Label("No playlists yet", systemImage: "music.note.list")
                } description: {
                    Text("Bring one over from Spotify, or make your own.")
                } actions: {
                    Button("Import Playlist") { model.playlists.importing = .choose }.buttonStyle(.glassProminent)
                    Button("New Playlist") { model.playlists.naming = [] }.buttonStyle(.glass)
                }
            }
        }
        .toolbar { ToolbarItem(placement: .topBarTrailing) { NewPlaylistMenu(model: model) } }
        .confirmationDialog("Delete “\(deleting?.name ?? "")”?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { playlist in
            Button("Delete Playlist", role: .destructive) { model.playlists.delete(playlist.id, withSongs: false) }
            Button("Delete Playlist and Downloads", role: .destructive) { model.playlists.delete(playlist.id, withSongs: true) }
        } message: { _ in
            Text("Its songs stay in your Library unless you delete the downloads too. Songs that are in another playlist are always kept.")
        }
    }

    private var artists: some View {
        List(model.savedArtists.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) { artist in
            NavigationLink(value: artist.page) {
                HStack(spacing: 14) {
                    ArtworkView(url: artist.cover, size: 48, cornerRadius: 24)
                    Text(artist.name).rowLineLimit(1)
                    Spacer(minLength: 0)
                    Text("\(artist.count)").foregroundStyle(.secondary).monospacedDigit().accessibilityLabel(plural(artist.count, "song"))
                }
            }
        }
        .listStyle(.plain)
        .overlay { if model.tracks.isEmpty { ContentUnavailableView("No artists yet", systemImage: "music.microphone") } }
    }

    private var albums: some View {
        ScrollView {
            LibraryGrid { ForEach(model.savedAlbums) { AlbumLink(model: model, track: $0, size: nil) } }
                .padding(.horizontal, 20)
                .padding(.bottom, 24)
        }
        .overlay { if model.savedAlbums.isEmpty { ContentUnavailableView("No albums yet", systemImage: "square.stack") } }
    }

    private func songs(_ tracks: [Track]) -> some View {
        let shown = switch order {
        case .added: tracks
        case .title: tracks.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .artist: tracks.sorted { ($0.artist ?? "").localizedStandardCompare($1.artist ?? "") == .orderedAscending }
        }
        return List {
            if !shown.isEmpty {
                HStack(spacing: 12) {
                    action("Play", "play.fill") { model.play(shown[0], in: shown) }
                    action("Shuffle", "shuffle") {
                        let mixed = shown.shuffled()
                        model.play(mixed[0], in: mixed)
                    }
                }
                .listRowSeparator(.hidden)
            }
            if shown.isEmpty, shelf == .favorites {
                ContentUnavailableView("No favorites yet", systemImage: "star", description: Text("Tap the star in the player to add a saved song."))
                    .listRowSeparator(.hidden)
            } else {
                LibrarySection(model: model, tracks: shown, isSearching: false, favorites: favorites, openPlayer: actions.openPlayer,
                               showSearch: actions.showSearch, updateDetails: actions.updateDetails)
            }
        }
        .listStyle(.plain)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu("Sort", systemImage: "arrow.up.arrow.down") {
                    Picker("Sort", selection: $order) { ForEach(SongOrder.allCases) { Text($0.rawValue).tag($0) } }
                }
                .tint(.primary)
            }
        }
    }

    private func action(_ title: String, _ symbol: String, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Label(title, systemImage: symbol)
                .font(.body.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(.quaternary, in: .rect(cornerRadius: 12))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.tint)
    }
}

private struct TabActionsKey: EnvironmentKey {
    static let defaultValue = TabActions(openPlayer: { _ in }, openSettings: {}, showSearch: {}, showLibrary: {}, updateDetails: { _ in })
}

extension EnvironmentValues {
    var tabActions: TabActions {
        get { self[TabActionsKey.self] }
        set { self[TabActionsKey.self] = newValue }
    }
}
