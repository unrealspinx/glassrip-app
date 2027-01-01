import PhotosUI
import SwiftUI

extension PageSong {
    init(_ song: PlaylistSong, saved: Track?) {
        id = song.id.uuidString
        title = saved?.title ?? song.found?.displayTitle ?? song.listed.title
        artists = saved?.info.artists ?? song.found?.artists ?? song.listed.artists
        duration = song.found?.duration ?? saved?.info.duration ?? song.listed.duration
        explicit = (song.found?.explicit ?? song.listed.explicit) == true
        number = nil
        artwork = song.found?.artwork
        result = song.found
        self.saved = saved
    }
}

/// A playlist on this iPhone, laid out like an album: its picture at the top with its colours running on behind the
/// songs, Shuffle, Play and the download button, the sort buttons, the songs, and how long it all is at the bottom.
struct PlaylistView: View {
    let model: AppModel
    let id: Playlist.ID

    @Environment(\.dismiss) private var dismiss
    @State private var art: MeltingStill?
    @State private var search = ""
    @State private var searching = false
    @State private var renaming = false
    @State private var newName = ""
    @State private var deleting = false
    @State private var askLossless = false
    @State private var choosingPicture = false
    @State private var picked: PhotosPickerItem?
    @State private var finding: PlaylistSong?

    private var store: PlaylistStore { model.playlists }

    private struct Row: Identifiable {
        let song: PlaylistSong
        let page: PageSong
        var id: UUID { song.id }
    }

    private func arranged(_ rows: [Row], _ playlist: Playlist) -> [Row] {
        let text = search.trimmingCharacters(in: .whitespaces)
        var list = text.isEmpty ? rows : rows.filter { row in
            (row.page.artists + [row.page.title, album(row)]).contains { $0.localizedStandardContains(text) }
        }
        func by(_ key: (Row) -> String) {
            let keys = Dictionary(list.map { ($0.id, key($0)) }) { first, _ in first }
            list.sort { (keys[$0.id] ?? "").localizedStandardCompare(keys[$1.id] ?? "") == .orderedAscending }
        }
        switch playlist.order ?? .list {
        case .list: break
        case .title: by { $0.page.title }
        case .artist: by { $0.page.artists.first ?? "" }
        case .album: by { album($0) }
        case .added: list = list.enumerated().sorted { ($0.element.song.added, $1.offset) > ($1.element.song.added, $0.offset) }.map(\.element)  // newest first
        case .length: list.sort { ($0.page.duration ?? 0) < ($1.page.duration ?? 0) }
        }
        return playlist.reversed == true ? list.reversed() : list
    }

    private func album(_ row: Row) -> String { row.page.saved?.album ?? row.song.found?.album ?? row.song.listed.album ?? "" }

    var body: some View {
        if let playlist = store[id] {
            page(playlist)
        } else {
            ContentUnavailableView("This playlist was deleted", systemImage: "music.note.list")
        }
    }

    private func page(_ playlist: Playlist) -> some View {
        let all = playlist.songs.map { Row(song: $0, page: PageSong($0, saved: model.saved($0))) }
        let shown = arranged(all, playlist)
        let progress = store.progress(of: playlist)
        return CoverPage(model: model, still: art, prompt: "Search this playlist", search: $search, searching: $searching) {
            header(playlist, shown, progress)
            status(playlist, progress)
            if all.count > 1 { sortButtons(playlist) }
            list(shown, playlist)
            footer(all, progress)
        }
        .toolbar { toolbarItems(playlist, shown) }
        .task(id: playlist.cover) { await showCover(playlist) }
        .alert("Rename Playlist", isPresented: $renaming) {
            TextField("Name", text: $newName)
            Button("Cancel", role: .cancel) {}
            Button("Rename") { store.rename(id, to: newName) }
        }
        .confirmationDialog("Switch “\(playlist.name)” to Lossless?", isPresented: $askLossless, titleVisibility: .visible) {
            Button("Switch to Lossless") { store.setLossless(true, id) }
        } message: {
            Text("Each Opus download is replaced once its lossless copy has arrived. Songs without one stay in Opus. Lossless files are about five times larger.")
        }
        .confirmationDialog("Delete “\(playlist.name)”?", isPresented: $deleting, titleVisibility: .visible) {
            Button("Delete Playlist", role: .destructive) { delete(withSongs: false) }
            if progress.saved > 0 { Button("Delete Playlist and Downloads", role: .destructive) { delete(withSongs: true) } }
        } message: {
            Text("Its songs stay in your Library unless you delete the downloads too. Songs that are in another playlist are always kept.")
        }
        .photosPicker(isPresented: $choosingPicture, selection: $picked, matching: .images)
        .onChange(of: picked) { _, item in
            guard let item else { return }
            picked = nil
            Task {
                if let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) { store.setPicture(image, of: id) }
            }
        }
        .sheet(item: $finding) { song in
            FindSongView(model: model, song: song) { store.choose($0, for: song.id, in: id) }
        }
    }

    // MARK: Parts

    private func header(_ playlist: Playlist, _ shown: [Row], _ progress: PlaylistStore.Progress) -> some View {
        VStack(spacing: 0) {
            Color.clear.aspectRatio(1, contentMode: .fit)  // the picture lies behind the page
                .padding(.top, MeltingArt.statusBar)
            VStack(spacing: 2) {
                Text(playlist.name)
                    .font(.title2.bold())
                    .multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
                if let owner = playlist.owner, !owner.isEmpty {
                    Text(owner).font(.body).foregroundStyle(.ink.opacity(0.8))
                }
                HStack(spacing: 4) {
                    Text("Playlist")
                    if progress.saved > 0, progress.lossless > 0 {
                        Text("·")
                        LosslessMarkView(width: 15, height: 9)
                        Text(progress.lossless == progress.saved ? "Lossless" : "\(progress.lossless) in Lossless")
                    }
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.ink.opacity(0.85))
                .accessibilityElement(children: .combine)
                download(playlist, shown, progress)
                    .padding(.top, 12)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 20)
            .padding(.top, 12)
        }
    }

    /// Shuffle, Play and the download button: a check mark once everything is here, Pause while songs are arriving.
    private func download(_ playlist: Playlist, _ shown: [Row], _ progress: PlaylistStore.Progress) -> some View {
        let isDone = progress.saved > 0 && progress.waiting + progress.failed + progress.unfound == 0
            && progress.saved == progress.songs - progress.missing
        let isBusy = !isDone && playlist.paused != true && progress.waiting + progress.unfound > 0 && store.problem == nil
        return PageActions(enabled: shown.contains { $0.page.queued != nil },
                           plus: { if isBusy { store.setPaused(true, id) } else if !isDone { store.downloadAll(id) } },
                           plusEnabled: isDone || model.client != nil,
                           plusSymbol: isDone ? "checkmark" : isBusy ? "pause.fill" : "arrow.down",
                           plusLabel: isDone ? "Downloaded" : isBusy ? "Pause Downloads" : "Download All") { play(shown, shuffled: $0) }
    }

    /// What is going on with the playlist, in a line under the buttons. Nothing once it is all here.
    @ViewBuilder
    private func status(_ playlist: Playlist, _ progress: PlaylistStore.Progress) -> some View {
        let found = progress.songs - progress.unfound
        let switching = playlist.lossless == true ? progress.saved - progress.lossless - progress.noLossless : 0
        if progress.unfound > 0 {
            line("Finding songs", found, progress.songs)
        } else if progress.waiting > 0 {
            line(playlist.paused == true ? "Paused" : "Downloading", progress.saved, progress.songs - progress.missing)
        } else if switching > 0 {
            if playlist.paused != true, let waiting = LosslessPolicy.waiting {
                note(waiting, "wifi.exclamationmark")
            } else {
                line(playlist.paused == true ? "Paused" : "Switching to Lossless", progress.saved - switching, progress.saved)
            }
        }
        if let problem = store.problem, progress.unfound + progress.waiting + switching > 0, playlist.paused != true {
            HStack {
                note(problem.message, "exclamationmark.triangle")
                Button("Try Again") { store.downloadAll(id) }.buttonStyle(.glass)
            }
            .padding(.trailing)
        }
        if progress.failed > 0 {
            HStack {
                note("\(plural(progress.failed, "song")) couldn't be downloaded.", "exclamationmark.triangle")
                Button("Try Again") { store.downloadAll(id) }.buttonStyle(.glass)
            }
            .padding(.trailing)
        }
    }

    private func line(_ what: String, _ done: Int, _ total: Int) -> some View {
        HStack(spacing: 12) {
            ProgressView(value: Double(done), total: Double(max(total, 1))).tint(.ink)
            Text("\(what) · \(done) of \(total)")
                .font(.footnote.monospacedDigit())
                .foregroundStyle(.ink.opacity(0.8))
                .fixedSize()
        }
        .padding(.horizontal)
        .accessibilityElement(children: .combine)
    }

    private func note(_ text: String, _ symbol: String) -> some View {
        Label(text, systemImage: symbol)
            .font(.footnote)
            .foregroundStyle(.ink.opacity(0.8))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal)
    }

    /// One button for each order. Tapping the chosen one again turns it around. Play follows what is shown.
    private func sortButtons(_ playlist: Playlist) -> some View {
        let chosen = playlist.order ?? .list
        let reversed = playlist.reversed == true
        return ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(Playlist.Order.allCases) { order in
                    let isChosen = order == chosen
                    Button {
                        withAnimation(.smooth) { store.setOrder(order, reversed: isChosen && !reversed, of: id) }
                    } label: {
                        HStack(spacing: 4) {
                            Text(order.name)
                            if isChosen {
                                Image(systemName: reversed ? "arrow.up" : "arrow.down")
                                    .font(.caption.weight(.bold))
                                    .contentTransition(.symbolEffect(.replace))
                            }
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(isChosen ? .paper : .ink)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 34)
                        .background(isChosen ? AnyShapeStyle(.ink) : AnyShapeStyle(.ink.opacity(0.14)), in: .capsule)
                        .contentShape(Rectangle().inset(by: -5))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Sort by \(order.name)")
                    .accessibilityValue(isChosen ? (reversed ? "Reversed" : "Chosen") : "")
                    .accessibilityAddTraits(isChosen ? .isSelected : [])
                }
            }
        }
        .contentMargins(.horizontal, 16, for: .scrollContent)
        .scrollIndicators(.hidden)
    }

    private func list(_ shown: [Row], _ playlist: Playlist) -> some View {
        let songs = shown.map(\.page)
        return LazyVStack(spacing: 0) {
            ForEach(shown) { row in
                PageSongRow(song: row.page, showArtwork: true, client: model.client, isCurrent: model.isCurrent(row.page),
                            isPlaying: model.player.isPlaying, isWorking: isWorking(row), find: { finding = row.song }) {
                    if model.isCurrent(row.page) { model.player.togglePlayPause() } else { playSongs(songs, from: row.page, model: model) }
                } playNext: {
                    if let queued = row.page.queued { model.enqueue(queued, next: true) }
                } addToQueue: {
                    if let queued = row.page.queued { model.enqueue(queued, next: false) }
                } playCopy: { copy in
                    playSongs(songs, from: row.page, as: copy, model: model)
                } more: {
                    if row.song.found != nil, row.page.saved?.isSaved != true {
                        Button("Download", systemImage: "arrow.down.circle") { store.download(row.id, in: id) }
                    }
                    Button(row.song.found == nil ? "Find Song…" : "Choose Another Version…", systemImage: "magnifyingglass") { finding = row.song }
                    AddToPlaylistMenu(model: model, songs: [row.song], except: id)
                    Button("Remove from Playlist", systemImage: "minus.circle", role: .destructive) { withAnimation { store.remove(row.id, from: id) } }
                }
                Divider().overlay(.ink.opacity(0.25)).padding(.leading, 76)
            }
        }
    }

    private func isWorking(_ row: Row) -> Bool {
        if case .downloading(id, row.id, _) = store.activity { return true }
        return false
    }

    @ViewBuilder
    private func footer(_ all: [Row], _ progress: PlaylistStore.Progress) -> some View {
        if all.isEmpty {
            Text("Add songs with “Add to Playlist” in any song's ··· menu.")
                .font(.subheadline)
                .foregroundStyle(.ink.opacity(0.7))
                .multilineTextAlignment(.center)
                .padding()
        } else {
            VStack(alignment: .leading, spacing: 2) {
                Text(songsAndLength(all.count, all.compactMap(\.page.duration).reduce(0, +)))
                if progress.missing > 0 { Text("\(plural(progress.missing, "song")) not found. Tap one to look for it.") }
                if progress.noLossless > 0 { Text("\(plural(progress.noLossless, "song")) without a lossless copy, kept in Opus") }
                if progress.waiting + progress.unfound > 0 { Text("Downloads go on while GlassRip is open or playing.") }
            }
            .font(.footnote)
            .foregroundStyle(.ink.opacity(0.7))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal)
        }
    }

    @ToolbarContentBuilder
    private func toolbarItems(_ playlist: Playlist, _ shown: [Row]) -> some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            Button("Search", systemImage: "magnifyingglass") { withAnimation(.smooth) { searching = true } }
                .disabled(searching)
            Menu("More", systemImage: "ellipsis") {
                Section {
                    Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
                        model.enqueue(shown.compactMap(\.page.queued), next: true, label: playlist.name)
                    }
                    Button("Add to Queue", systemImage: "text.line.last.and.arrowtriangle.forward") {
                        model.enqueue(shown.compactMap(\.page.queued), next: false, label: playlist.name)
                    }
                }
                Section {
                    Toggle(isOn: Binding(get: { playlist.lossless == true }, set: { on in
                        if on { askLossless = true } else { store.setLossless(false, id) }
                    })) {
                        Label { Text("Lossless Downloads") } icon: { LosslessIcon.menu }
                    }
                    if playlist.lossless == true, playlist.songs.contains(where: { $0.noLossless == true }) {
                        Button("Look Again for Lossless", systemImage: "arrow.clockwise") { store.setLossless(true, id) }
                    }
                }
                Section {
                    Button("Rename…", systemImage: "pencil") {
                        newName = playlist.name
                        renaming = true
                    }
                    Button("Choose Cover…", systemImage: "photo") { choosingPicture = true }
                    if let link = playlist.link.flatMap({ URL(string: $0) }) { ShareLink(item: link) }
                }
                Button("Delete Playlist…", systemImage: "trash", role: .destructive) { deleting = true }
            }
        }
    }

    // MARK: Actions

    private func play(_ shown: [Row], shuffled: Bool) {
        let playable = shown.map(\.page).filter { $0.queued != nil }
        let songs = shuffled ? playable.shuffled() : playable
        if let first = songs.first { playSongs(songs, from: first, model: model) }
    }

    private func delete(withSongs: Bool) {
        dismiss()
        store.delete(id, withSongs: withSongs)
    }

    private func showCover(_ playlist: Playlist) async {
        guard let url = store.coverURL(of: playlist) else {
            art = nil
            return
        }
        let still = await CoverStills.still(url)
        guard !Task.isCancelled else { return }
        withAnimation(.smooth) { art = still }
    }
}

/// Looks for a song the computer didn't find, or for another version of it.
private struct FindSongView: View {
    let model: AppModel
    let song: PlaylistSong
    let choose: (SearchResult) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var results: [SearchResult] = []
    @State private var problem: Notice?
    @State private var isSearching = false

    var body: some View {
        NavigationStack {
            List {
                if let problem { NoticeView(notice: problem) }
                ForEach(results) { result in
                    Button {
                        choose(result)
                        dismiss()
                    } label: {
                        HStack(spacing: 12) {
                            RemoteArtwork(path: result.artwork, client: model.client, size: 48, cornerRadius: 6)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(result.displayTitle).rowLineLimit(1)
                                Text([result.artistText, result.album].compactMap { $0 }.joined(separator: " · "))
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .rowLineLimit(1)
                            }
                            Spacer(minLength: 4)
                            if let duration = result.duration {
                                Text(PlaybackScrubber.format(duration)).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                if results.isEmpty, problem == nil {
                    if isSearching { ProgressView().frame(maxWidth: .infinity) } else if !query.isEmpty { ContentUnavailableView.search(text: query) }
                }
            }
            .listStyle(.plain)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Title and artist")
            .navigationTitle("Find Song")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark") { dismiss() } } }
            .onAppear { if query.isEmpty { query = ([song.listed.title] + song.listed.artists.prefix(1)).joined(separator: " ") } }
            .task(id: query) { await search() }
        }
    }

    private func search() async {
        let text = query.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else {
            results = []
            return
        }
        isSearching = true
        defer { isSearching = false }
        guard (try? await Task.sleep(for: .milliseconds(400))) != nil else { return }
        do {
            let found = try await model.reach { try await $0.search(text, source: .youtube) }.answer.results
            guard !Task.isCancelled else { return }
            results = found
            problem = nil
        } catch {
            guard !Task.isCancelled else { return }
            problem = ServerClient.describe(error)
        }
    }
}

/// "Add to Playlist" for a song's menu, with the playlists in it and one for a new one.
struct AddToPlaylistMenu: View {
    let model: AppModel
    let songs: [PlaylistSong]
    /// The playlist the song is being looked at in.
    var except: Playlist.ID?

    var body: some View {
        Menu("Add to Playlist", systemImage: "text.badge.plus") {
            Button("New Playlist…", systemImage: "plus") { model.playlists.naming = copies }
            ForEach(model.playlists.all.filter { $0.id != except }) { playlist in
                Button(playlist.name) { model.playlists.add(copies, to: playlist.id) }
            }
        }
    }

    /// New entries: the same song can be in several playlists.
    private var copies: [PlaylistSong] {
        songs.map { song in
            var copy = PlaylistSong(listed: song.listed)
            copy.found = song.found
            copy.file = song.file
            copy.notFound = song.notFound
            return copy
        }
    }
}

/// Asks for a new playlist's name, over whichever screen asked for one.
struct NewPlaylistAlert: ViewModifier {
    let model: AppModel
    /// False while another view shows it.
    var isActive = true
    @State private var name = ""

    func body(content: Content) -> some View {
        content.alert("New Playlist", isPresented: Binding(get: { isActive && model.playlists.naming != nil },
                                                           set: { if !$0, isActive { model.playlists.naming = nil } }),
                      presenting: model.playlists.naming) { songs in
            TextField("Name", text: $name)
            Button("Cancel", role: .cancel) { name = "" }
            Button("Create") {
                let given = name.trimmingCharacters(in: .whitespacesAndNewlines)
                let title = given.isEmpty ? "New Playlist" : given
                name = ""
                model.playlists.create(title, songs: songs)
                model.showNotice(Notice(kind: .success, message: songs.isEmpty ? "“\(title)” is in your Library." : "Added to “\(title)”."))
            }
        }
    }
}
